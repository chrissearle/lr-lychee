--[[----------------------------------------------------------------------------
LycheeReconcile.lua - Match local published photos to remote Lychee photos
and repair mismatched remote IDs/URLs through the Lightroom SDK.

Installed as Library > Plug-in Extras > Reconcile Lychee Album.
Select the published Lychee collection in Publish Services first.
------------------------------------------------------------------------------]]

local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrLogger = import 'LrLogger'
local LrPrefs = import 'LrPrefs'

local LycheeAPI = require 'LycheeAPI'

local logger = LrLogger('LycheePlugin')
logger:enable('logfile')

local PLUGIN_ID = 'org.chrissearle.lightroom.lychee'
local DETAIL_LIMIT = 25

local function galleryUrl(settings, albumId, photoId)
    local base = (settings.gallery_url or ''):gsub('/+$', '')
    return base .. '/gallery/' .. tostring(albumId) .. '/' .. tostring(photoId)
end

local function getStoredHash(photoId)
    if not photoId or photoId == '' then return nil end
    return LrPrefs.prefsForPlugin()['hash_' .. tostring(photoId)]
end

local function clearStoredHash(photoId)
    if not photoId or photoId == '' then return end
    LrPrefs.prefsForPlugin()['hash_' .. tostring(photoId)] = nil
end

local function addKey(keys, seen, name)
    if not name or name == '' then return end
    local key = LycheeAPI.normalizeFilename(name)
    if key ~= '' and not seen[key] then
        seen[key] = true
        table.insert(keys, key)
    end
end

-- Filenames/titles by which a remote photo may be matched: original_name and
-- title. (Lychee uploads normally have original_name null and the filename in
-- title; once updatePhotoMetadata runs, title becomes the Lightroom title.)
local function remoteKeys(photo)
    local keys, seen = {}, {}
    addKey(keys, seen, photo.original_name)
    addKey(keys, seen, photo.title)
    return keys
end

local function remoteEffectiveName(photo)
    local original = photo.original_name or ''
    if original ~= '' then return original end
    return photo.title or ''
end

local function remoteChecksum(photo)
    local checksum = photo.original_checksum or photo.checksum
    if checksum and checksum ~= '' then
        return tostring(checksum):lower()
    end
    return nil
end

-- Prefer a copy already pointed to by Lightroom, then one the plugin tracks via
-- stored render hash, then the newest upload.
local function chooseCanonicalRemoteCopy(photos, pointedByIds)
    local pointed, tracked, newest
    for _, photo in ipairs(photos) do
        if photo.id then
            local created = photo.created_at or ''
            if pointedByIds and pointedByIds[photo.id] then
                if not pointed or created > (pointed.created_at or '') then
                    pointed = photo
                end
            end
            if getStoredHash(photo.id) then
                if not tracked or created > (tracked.created_at or '') then
                    tracked = photo
                end
            end
            if not newest or created > (newest.created_at or '') then
                newest = photo
            end
        end
    end
    return pointed or tracked or newest
end

local function findActivePublishedCollection(catalog)
    local sources = catalog:getActiveSources() or {}
    for _, source in ipairs(sources) do
        if source.type and source:type() == 'LrPublishedCollection' then
            return source
        end
    end
    return nil
end

local function shortId(id)
    if not id or id == '' then return '(none)' end
    id = tostring(id)
    if #id > 10 then
        return id:sub(1, 8) .. '…'
    end
    return id
end

local function sortByFileName(list)
    table.sort(list, function(a, b)
        return tostring(a.fileName or '') < tostring(b.fileName or '')
    end)
end

local function addDetailSection(lines, heading, items, formatter)
    if #items == 0 then return end
    table.insert(lines, '')
    table.insert(lines, heading .. ' (' .. #items .. '):')
    for i, item in ipairs(items) do
        if i > DETAIL_LIMIT then
            table.insert(lines, '  … and ' .. (#items - DETAIL_LIMIT) .. ' more')
            break
        end
        table.insert(lines, '  • ' .. formatter(item))
    end
end

LrFunctionContext.postAsyncTaskWithContext('Reconcile Lychee Album', function(context)
    LrDialogs.attachErrorDialogToFunctionContext(context)

    local catalog = LrApplication.activeCatalog()
    local collection = findActivePublishedCollection(catalog)
    if not collection then
        LrDialogs.message('Reconcile Lychee Album',
            'Select a published Lychee collection in the Publish Services panel, then run Reconcile again.',
            'info')
        return
    end

    local service = collection:getService()
    if service and service.getPluginId then
        local pluginId = service:getPluginId()
        if pluginId and pluginId ~= PLUGIN_ID then
            LrDialogs.message('Reconcile Lychee Album',
                'The selected published collection belongs to a different publish service.',
                'warning')
            return
        end
    end

    local summary = collection:getCollectionInfoSummary()
    local settings = (summary and summary.publishSettings) or {}
    if not settings.gallery_url or settings.gallery_url == '' or
        not settings.api_token or settings.api_token == '' then
        LrDialogs.message('Reconcile Lychee Album',
            'The selected published collection is not configured for Lychee Gallery.',
            'warning')
        return
    end

    local albumId = summary.remoteId
    if not albumId or albumId == '' then
        LrDialogs.message('Reconcile Lychee Album',
            'This collection has not been published to Lychee yet (no album ID).',
            'warning')
        return
    end

    local collectionName = summary.name or collection:getName() or 'Lychee Collection'
    logger:info('Reconcile: starting for "' .. collectionName .. '" (' .. tostring(albumId) .. ')')

    -- 1. Fetch all remote photos.
    local albumData, albumErr = LycheeAPI.getAlbumPhotosAll(settings, albumId)
    if not albumData then
        LrDialogs.message('Reconcile Failed',
            'Could not load remote album: ' .. tostring(albumErr or 'unknown'), 'critical')
        return
    end
    local remotePhotos = albumData.photos or {}

    -- 2. Gather local photos and their Lightroom publication records.
    local localPhotos = collection:getPhotos() or {}
    local publishedPhotos = collection:getPublishedPhotos() or {}

    local pubByPhotoKey = {}
    for _, pub in ipairs(publishedPhotos) do
        local photo = pub:getPhoto()
        if photo then
            local key = photo.localIdentifier or tostring(photo)
            pubByPhotoKey[key] = pub
        end
    end

    local localEntries = {}
    local seenPubKeys = {}
    local pointedByIds = {}

    local function addLocalEntry(photo)
        local path = photo:getRawMetadata('path')
        local fileName = path and LrPathUtils.leafName(path) or ''
        local photoKey = photo.localIdentifier or tostring(photo)
        local pub = pubByPhotoKey[photoKey]
        if pub then
            seenPubKeys[photoKey] = true
            local oldId = pub:getRemoteId()
            if oldId and oldId ~= '' then
                pointedByIds[oldId] = true
            end
        end
        local keys, seenKeys = {}, {}
        addKey(keys, seenKeys, fileName)
        local title = photo:getFormattedMetadata('title')
        if title and title ~= '' then
            addKey(keys, seenKeys, title)
        end
        table.insert(localEntries, {
            photo = photo,
            fileName = fileName,
            keys = keys,
            pub = pub,
        })
    end

    for _, photo in ipairs(localPhotos) do
        addLocalEntry(photo)
    end
    -- Safety: include any published record whose photo was not returned by
    -- getPhotos() (e.g. stale membership edge cases).
    for _, pub in ipairs(publishedPhotos) do
        local photo = pub:getPhoto()
        if photo then
            local photoKey = photo.localIdentifier or tostring(photo)
            if not seenPubKeys[photoKey] then
                seenPubKeys[photoKey] = true
                addLocalEntry(photo)
            end
        end
    end

    -- 3. Clean up duplicates only when the remote copies are byte-identical
    -- (same Lychee checksum). Same-name copies with different checksums are
    -- reported as ambiguous and left untouched, since they may be distinct
    -- photos that share a title or filename.
    local remoteById = {}
    local primaryGroups = {}
    for _, photo in ipairs(remotePhotos) do
        if photo.id then
            remoteById[photo.id] = photo
        end
        local key = LycheeAPI.normalizeFilename(remoteEffectiveName(photo))
        if key ~= '' then
            primaryGroups[key] = primaryGroups[key] or {}
            table.insert(primaryGroups[key], photo)
        end
    end

    local duplicateCleanups = {}
    local duplicateDeleteCount = 0
    local ambiguousRemoteGroups = {}
    for key, group in pairs(primaryGroups) do
        if #group > 1 then
            local checksum = remoteChecksum(group[1])
            local identical = checksum ~= nil
            if identical then
                for _, photo in ipairs(group) do
                    if remoteChecksum(photo) ~= checksum then
                        identical = false
                        break
                    end
                end
            end
            if identical then
                local keep = chooseCanonicalRemoteCopy(group, pointedByIds)
                if keep and keep.id then
                    local extras = {}
                    for _, photo in ipairs(group) do
                        if photo.id and photo.id ~= keep.id then
                            table.insert(extras, photo.id)
                        end
                    end
                    if #extras > 0 then
                        table.insert(duplicateCleanups, {
                            fileName = keep.title or keep.original_name or key,
                            keepId = keep.id,
                            extraIds = extras,
                        })
                        duplicateDeleteCount = duplicateDeleteCount + #extras
                        for _, id in ipairs(extras) do
                            remoteById[id] = nil
                        end
                        primaryGroups[key] = { keep }
                    end
                end
            else
                table.insert(ambiguousRemoteGroups, {
                    fileName = remoteEffectiveName(group[1]),
                    count = #group,
                })
            end
        end
    end

    -- 4. Build remote lookup index by all remote keys (original_name/title).
    local remoteByKey = {}
    local remoteKeySets = {}
    for _, photo in ipairs(remotePhotos) do
        if photo.id and remoteById[photo.id] then
            local keys = remoteKeys(photo)
            remoteKeySets[photo.id] = keys
            for _, key in ipairs(keys) do
                remoteByKey[key] = remoteByKey[key] or {}
                table.insert(remoteByKey[key], photo)
            end
        end
    end

    local function remoteMatchesEntry(remote, entry)
        local keys = remoteKeySets[remote.id] or {}
        for _, rk in ipairs(keys) do
            for _, lk in ipairs(entry.keys) do
                if rk == lk then
                    return true
                end
            end
        end
        return false
    end

    -- 5. Match local photos to remote photos, claiming each remote at most once.
    -- Pass 1: keep a valid existing Lightroom remoteId when its remote photo's
    -- filename/title still matches this local photo.
    -- Pass 2: match remaining local photos by filename/title to unclaimed remote
    -- photos (handles shifted IDs and fresh/adopted photos).
    local claimedRemote = {}

    for _, entry in ipairs(localEntries) do
        local oldId = entry.pub and entry.pub:getRemoteId() or nil
        local remote = oldId and remoteById[oldId]
        if remote and not claimedRemote[remote.id] and remoteMatchesEntry(remote, entry) then
            entry.remote = remote
            claimedRemote[remote.id] = entry
        end
    end

    for _, entry in ipairs(localEntries) do
        if not entry.remote then
            local candidates = {}
            local seenCandidates = {}
            for _, key in ipairs(entry.keys) do
                for _, remote in ipairs(remoteByKey[key] or {}) do
                    if not claimedRemote[remote.id] and not seenCandidates[remote.id] then
                        seenCandidates[remote.id] = true
                        table.insert(candidates, remote)
                    end
                end
            end
            if #candidates == 1 then
                entry.remote = candidates[1]
                claimedRemote[candidates[1].id] = entry
            elseif #candidates > 1 then
                entry.ambiguousRemotes = candidates
            end
        end
    end

    local matchedCount = 0
    local mismatches = {}
    local missingOnline = {}
    local needsPublish = {}
    local adoptions = {}
    local ambiguousLocal = {}

    for _, entry in ipairs(localEntries) do
        if entry.remote then
            matchedCount = matchedCount + 1
            local remote = entry.remote
            local desiredUrl = galleryUrl(settings, albumId, remote.id)
            if entry.pub then
                local oldId = entry.pub:getRemoteId()
                local oldUrl = entry.pub:getRemoteUrl()
                if oldId ~= remote.id or oldUrl ~= desiredUrl then
                    table.insert(mismatches, {
                        fileName = entry.fileName,
                        oldId = oldId,
                        oldUrl = oldUrl,
                        newId = remote.id,
                        newUrl = desiredUrl,
                        pub = entry.pub,
                    })
                end
            else
                table.insert(adoptions, {
                    fileName = entry.fileName,
                    photo = entry.photo,
                    newId = remote.id,
                    newUrl = desiredUrl,
                })
            end
        elseif entry.ambiguousRemotes then
            table.insert(ambiguousLocal, {
                fileName = entry.fileName,
                count = #entry.ambiguousRemotes,
            })
        elseif entry.pub then
            local oldId = entry.pub:getRemoteId()
            if oldId and oldId ~= '' then
                table.insert(missingOnline, {
                    fileName = entry.fileName,
                    oldId = oldId,
                    pub = entry.pub,
                })
            else
                table.insert(needsPublish, { fileName = entry.fileName })
            end
        else
            table.insert(needsPublish, { fileName = entry.fileName })
        end
    end

    -- Remote photos never claimed by a local photo (left untouched).
    local orphans = {}
    for _, photo in ipairs(remotePhotos) do
        if photo.id and remoteById[photo.id] and not claimedRemote[photo.id] then
            table.insert(orphans, {
                fileName = remoteEffectiveName(photo),
                id = photo.id,
            })
        end
    end

    sortByFileName(mismatches)
    sortByFileName(missingOnline)
    sortByFileName(adoptions)
    sortByFileName(needsPublish)
    sortByFileName(ambiguousLocal)
    sortByFileName(orphans)
    sortByFileName(duplicateCleanups)
    sortByFileName(ambiguousRemoteGroups)

    -- 6. Build the summary / confirmation dialog.
    local lines = {}
    table.insert(lines, 'Collection: ' .. collectionName)
    table.insert(lines, string.format('Local photos: %d   Remote photos: %d', #localEntries, #remotePhotos))
    table.insert(lines, '')
    table.insert(lines, string.format('Matched: %d', matchedCount))
    table.insert(lines, string.format('Remote ID/URL mismatches to fix: %d', #mismatches))
    table.insert(lines, string.format('Identical remote duplicates to remove: %d', duplicateDeleteCount))
    table.insert(lines, string.format('Ambiguous remote same-name copies (left untouched): %d groups', #ambiguousRemoteGroups))
    table.insert(lines, string.format('Local photos missing online (marked for republish): %d', #missingOnline))
    table.insert(lines, string.format('Local photos without publication record yet: %d', #adoptions + #needsPublish))
    table.insert(lines, string.format('Ambiguous local matches (left untouched): %d', #ambiguousLocal))
    table.insert(lines, string.format('Remote photos with no local match (left untouched): %d', #orphans))

    addDetailSection(lines, 'Remote ID mismatches', mismatches, function(item)
        return string.format('%s: %s → %s', item.fileName, shortId(item.oldId), shortId(item.newId))
    end)
    addDetailSection(lines, 'Identical duplicate remote copies', duplicateCleanups, function(item)
        local names = {}
        for _, id in ipairs(item.extraIds) do
            table.insert(names, shortId(id))
        end
        return string.format('%s: keeping %s, removing %s',
            item.fileName, shortId(item.keepId), table.concat(names, ', '))
    end)
    addDetailSection(lines, 'Ambiguous remote same-name copies', ambiguousRemoteGroups, function(item)
        return string.format('%s (%d copies, different checksums — not removed)', item.fileName, item.count)
    end)
    addDetailSection(lines, 'Local photos missing online', missingOnline, function(item)
        return string.format('%s (was %s)', item.fileName, shortId(item.oldId))
    end)
    addDetailSection(lines, 'Local photos to adopt', adoptions, function(item)
        return string.format('%s → %s', item.fileName, shortId(item.newId))
    end)
    addDetailSection(lines, 'Local photos to upload on next publish', needsPublish, function(item)
        return item.fileName
    end)
    addDetailSection(lines, 'Ambiguous local matches', ambiguousLocal, function(item)
        return string.format('%s (%d remote candidates)', item.fileName, item.count)
    end)
    addDetailSection(lines, 'Remote photos with no local match', orphans, function(item)
        return string.format('%s (%s)', item.fileName, shortId(item.id))
    end)

    local hasFixes = (#mismatches > 0) or (#duplicateCleanups > 0) or
        (#missingOnline > 0) or (#adoptions > 0)

    if not hasFixes then
        if #orphans > 0 or #needsPublish > 0 or #ambiguousLocal > 0 or #ambiguousRemoteGroups > 0 then
            LrDialogs.message('Reconcile Lychee Album', table.concat(lines, '\n'), 'info')
        else
            LrDialogs.message('Reconcile Lychee Album',
                'Everything is in sync.\n\n' .. table.concat(lines, '\n'), 'info')
        end
        return
    end

    local confirmResult = LrDialogs.confirm(
        'Apply ' .. tostring(#mismatches + #adoptions + #missingOnline + duplicateDeleteCount) ..
            ' fix(es) to reconcile this album?',
        table.concat(lines, '\n'),
        'Apply Fixes',
        'Cancel')
    if confirmResult ~= 'ok' then
        logger:info('Reconcile: cancelled by user for "' .. collectionName .. '"')
        return
    end

    -- 7. Apply remote duplicate deletions first (HTTP, outside catalog gate).
    local deleteFailures = {}
    for _, cleanup in ipairs(duplicateCleanups) do
        logger:info('Reconcile: removing ' .. #cleanup.extraIds .. ' identical duplicate copies of "' ..
            cleanup.fileName .. '" (keeping ' .. tostring(cleanup.keepId) .. ')')
        local ok, err = LycheeAPI.deletePhotos(settings, cleanup.extraIds, albumId)
        if ok then
            for _, id in ipairs(cleanup.extraIds) do
                clearStoredHash(id)
            end
        else
            logger:warn('Reconcile: could not remove duplicates of "' .. cleanup.fileName ..
                '": ' .. tostring(err))
            table.insert(deleteFailures, cleanup.fileName .. ': ' .. tostring(err))
        end
    end

    -- 8. Apply catalog fixes. Lightroom flushes object changes to SQLite when a
    -- write gate completes, so IDs that are moving between photos are cleared in
    -- a first gate (including missingOnline rows, whose old IDs may be reused by
    -- another photo) and assigned in a second gate. If the second gate fails,
    -- restore the original IDs/URLs in a rollback gate.
    logger:info('Reconcile: applying ' .. #mismatches .. ' ID updates, ' ..
        #adoptions .. ' adoptions, ' .. #missingOnline .. ' republish flags')

    local localCollectionId = collection.localIdentifier or 0

    if #mismatches > 0 or #missingOnline > 0 then
        catalog:withWriteAccessDo('Reconcile Lychee album (phase 1)', function()
            local n = 0
            for _, change in ipairs(mismatches) do
                n = n + 1
                change.pub:setRemoteId(string.format('lychee-reconcile-tmp-%d-%d',
                    localCollectionId, n))
            end
            for _, item in ipairs(missingOnline) do
                n = n + 1
                item.pub:setRemoteId(string.format('lychee-reconcile-missing-tmp-%d-%d',
                    localCollectionId, n))
            end
        end, { timeout = 30 })
    end

    if #mismatches > 0 or #missingOnline > 0 or #adoptions > 0 then
        local phase2Ok, phase2Err = LrFunctionContext.pcallWithContext(
            'Reconcile Lychee album', function()
                catalog:withWriteAccessDo('Reconcile Lychee album', function()
                    for _, change in ipairs(mismatches) do
                        change.pub:setRemoteId(change.newId)
                        change.pub:setRemoteUrl(change.newUrl)
                        logger:info('Reconcile: ' .. change.fileName .. ' ' ..
                            tostring(change.oldId) .. ' -> ' .. tostring(change.newId))
                    end
                    for _, item in ipairs(missingOnline) do
                        item.pub:setEditedFlag(true)
                        logger:info('Reconcile: marked "' .. item.fileName .. '" for republish')
                    end
                    for _, item in ipairs(adoptions) do
                        collection:addPhotoByRemoteId(item.photo, item.newId, item.newUrl, true)
                        logger:info('Reconcile: adopted "' .. item.fileName .. '" as ' .. tostring(item.newId))
                    end
                end, { timeout = 30 })
            end)

        if not phase2Ok then
            logger:warn('Reconcile: phase 2 failed, restoring original IDs: ' .. tostring(phase2Err))
            local restoreOk = LrFunctionContext.pcallWithContext(
                'Reconcile rollback', function()
                    catalog:withWriteAccessDo('Reconcile Lychee album rollback', function()
                        for _, change in ipairs(mismatches) do
                            change.pub:setRemoteId(change.oldId)
                            change.pub:setRemoteUrl(change.oldUrl)
                        end
                        for _, item in ipairs(missingOnline) do
                            item.pub:setRemoteId(item.oldId)
                        end
                    end, { timeout = 30 })
                end)
            if restoreOk then
                LrDialogs.message('Reconcile Failed',
                    'Could not apply changes; original remote IDs were restored.\n\n' ..
                    tostring(phase2Err), 'critical')
            else
                LrDialogs.message('Reconcile Failed',
                    'Could not apply changes and rollback also failed. Run Reconcile again to recover.\n\n' ..
                    tostring(phase2Err), 'critical')
            end
            return
        end
    end

    -- 9. Report result.
    local resultLines = { 'Reconcile complete for "' .. collectionName .. '".' }
    if #mismatches > 0 then
        table.insert(resultLines, string.format('• Fixed %d remote ID/URL mapping(s).', #mismatches))
    end
    if #adoptions > 0 then
        table.insert(resultLines, string.format('• Adopted %d existing remote photo(s).', #adoptions))
    end
    if duplicateDeleteCount > #deleteFailures then
        table.insert(resultLines, string.format('• Removed %d identical duplicate remote cop%s.',
            duplicateDeleteCount - #deleteFailures, (duplicateDeleteCount - #deleteFailures) == 1 and 'y' or 'ies'))
    end
    if #deleteFailures > 0 then
        table.insert(resultLines, string.format('• Failed to remove duplicates for %d file(s) (see log).', #deleteFailures))
    end
    if #missingOnline > 0 then
        table.insert(resultLines, string.format(
            '• Marked %d photo(s) for republish — click Publish to upload them.', #missingOnline))
    end
    if #ambiguousRemoteGroups > 0 then
        table.insert(resultLines, string.format(
            '• %d same-name remote group(s) had different checksums and were left untouched.', #ambiguousRemoteGroups))
    end
    if #orphans > 0 then
        table.insert(resultLines, string.format('• %d remote photo(s) have no local match and were left untouched.', #orphans))
    end
    if #ambiguousLocal > 0 then
        table.insert(resultLines, string.format('• %d local photo(s) had ambiguous remote matches and were left untouched.', #ambiguousLocal))
    end
    if #needsPublish > 0 then
        table.insert(resultLines, string.format('• %d local photo(s) still need a first publish.', #needsPublish))
    end

    logger:info('Reconcile: finished for "' .. collectionName .. '" — mismatches=' .. #mismatches ..
        ', duplicatesRemoved=' .. tostring(duplicateDeleteCount - #deleteFailures) ..
        ', markedForRepublish=' .. #missingOnline ..
        ', adoptions=' .. #adoptions .. ', orphans=' .. #orphans)

    LrDialogs.message('Lychee Reconcile Complete', table.concat(resultLines, '\n'), 'info')
end)
