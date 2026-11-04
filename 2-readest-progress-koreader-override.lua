-- Readest-compatible progress override for KOReader / CREngine EPUBs.
--
-- This patch replaces ReaderRolling:getLastPercent() for supported,
-- paginated EPUBs. It does NOT change current_page, XPointers, navigation,
-- getLastProgress(), or the physical reading position.
--
-- Progress source / fallback hierarchy:
--   1. Foliate/Readest SectionProgress weighting when the EPUB spine,
--      section sizes, and current page-to-section mapping are available.
--   2. Foliate-compatible partial-size behavior: an unreadable or zero-size
--      section gets weight 0; use the remaining positive linear section sizes.
--   3. Readest's page-pair fallback when no continuous EPUB fraction exists:
--      (zero-based current page + 1) / total pages. KOReader current_page is
--      already one-based, so this is current_page / total_pages.
--   4. KOReader's original getLastPercent() for non-page view or if the page
--      pair itself is unavailable.
--
-- It:
--   1. Reads the EPUB container.xml and OPF through CreDocument.
--   2. Resolves the OPF manifest and spine in spine order.
--   3. Measures each spine resource using the byte length returned by
--      getDocumentFileContent(). Foliate uses ZIP central-directory
--      uncompressedSize for the same purpose.
--   4. Maps rendered KOReader pages to DocFragment[N].
--   5. Replaces the reader-level percentage API while preserving physical
--      page numbers and XPointer-based progress.
--
-- Install in ~/.config/koreader/patches/ and restart KOReader.
-- Disable/remove older ReadestProgressProbe/Shadow patches before installing.
-- Tested against the API surface in KOReader v2026.07.1.

local ReaderRolling = require("apps/reader/modules/readerrolling")
local ReaderFooter = require("apps/reader/modules/readerfooter")
local logger = require("logger")

local states = setmetatable({}, { __mode = "k" })

-- Progress retention during rendering-cache invalidation.
local time = require("ui/time")
local progress_tracking = setmetatable({}, { __mode = "k" })

-- Retry transient cache construction failures.
local REBUILD_RETRY_INTERVAL = time.ms(500)

-- Safety timeout only when KOReader has not announced a
-- partial rerender and has not announced a completed rerender.
local UNCONFIRMED_REBUILD_TIMEOUT = time.s(30)

local MAX_SCAN_PAGES = 10000

local function log(...)
    logger.info("[ReadestProgress] ", ...)
end

local function get_progress_tracking(rolling)
    if not rolling then return nil end

    local tracking = progress_tracking[rolling]
    if not tracking then
        tracking = {}
        progress_tracking[rolling] = tracking
    end

    return tracking
end

-- Determine whether we must retain the previous valid percentage.
local function progress_hold_active(rolling, document)
    local tracking = rolling and progress_tracking[rolling]

    if not tracking
        or tracking.document ~= document
        or not tracking.hold_active then
        return false
    end

    local now = time.monotonic()
    local started = tracking.hold_started_at or now
    local elapsed = now - started

    -- A confirmed partial rerender remains pending until KOReader
    -- reloads the fully rendered document. Never expire it by time.
    if tracking.awaiting_full_rerender then
        return true, elapsed
    end

    -- Only apply the safety timeout when no partial rerender
    -- lifecycle has been confirmed.
    if elapsed > UNCONFIRMED_REBUILD_TIMEOUT then
        tracking.hold_active = false
        tracking.hold_started_at = nil
        tracking.last_good_fraction = nil
        tracking.layout_ready = false

        log("PROGRESS HOLD EXPIRED ; elapsed=",
            string.format("%.2fs", time.to_number(elapsed)))

        return false, elapsed
    end

    return true, elapsed
end

-- Start or continue retaining the last valid percentage.
local function begin_progress_hold(rolling, document)
    if not rolling or not document then return nil end

    local tracking = get_progress_tracking(rolling)

    -- Never carry a percentage between documents.
    if tracking.document ~= document then
        tracking.document = document
        tracking.last_good_fraction = nil
        tracking.hold_active = false
        tracking.hold_started_at = nil
        tracking.awaiting_full_rerender = false
    end

    -- Repeated invalidations within the same rendering cycle
    -- must NOT restart the hold or discard the previous value.
    if not tracking.hold_active then
        tracking.hold_started_at = time.monotonic()
    end

    tracking.document = document
    tracking.hold_active = true
    tracking.layout_ready = false

    return tracking
end

-- Remember a successful weighted calculation.
local function remember_readest_fraction(rolling, fraction)
    if not rolling or type(fraction) ~= "number" then return end

    local tracking = get_progress_tracking(rolling)

    tracking.document = rolling.ui and rolling.ui.document
    tracking.last_good_fraction = fraction

    -- A successful new calculation ends the hold.
    tracking.hold_active = false
    tracking.hold_started_at = nil
    tracking.layout_ready = false
    tracking.awaiting_full_rerender = false
end

local function fragment_index(xpointer)
    if type(xpointer) ~= "string" then return nil end
    return tonumber(xpointer:match("DocFragment%[(%d+)%]"))
end

local function safe_call(object, method_name, ...)
    local method = object and object[method_name]
    if type(method) ~= "function" then
        return nil, "method unavailable: " .. tostring(method_name)
    end
    local ok, value = pcall(method, object, ...)
    if not ok then return nil, tostring(value) end
    return value
end

local function decode_xml_entities(value)
    if not value or not value:find("&", 1, true) then return value end
    value = value:gsub("&amp;", "&")
        :gsub("&lt;", "<")
        :gsub("&gt;", ">")
        :gsub("&quot;", '"')
        :gsub("&apos;", "'")
    return value
end

local function parse_attributes(source)
    local attrs = {}
    local i, length = 1, #source
    while i <= length do
        while i <= length and source:sub(i, i):match("%s") do i = i + 1 end
        if i > length or source:sub(i, i) == "/" then break end

        local name_start = i
        while i <= length and source:sub(i, i):match("[%w_:%-%.]") do
            i = i + 1
        end
        if i == name_start then
            i = i + 1
        else
            local name = source:sub(name_start, i - 1)
            while i <= length and source:sub(i, i):match("%s") do i = i + 1 end
            if source:sub(i, i) ~= "=" then
                -- Boolean/invalid attribute; skip to the next whitespace.
                while i <= length and not source:sub(i, i):match("%s") do
                    i = i + 1
                end
            else
                i = i + 1
                while i <= length and source:sub(i, i):match("%s") do i = i + 1 end
                local quote = source:sub(i, i)
                if quote == '"' or quote == "'" then
                    i = i + 1
                    local value_start = i
                    local close = source:find(quote, i, true)
                    if not close then break end
                    attrs[name] = decode_xml_entities(source:sub(value_start, close - 1))
                    i = close + 1
                else
                    local value_start = i
                    while i <= length and not source:sub(i, i):match("[%s>]" ) do
                        i = i + 1
                    end
                    attrs[name] = decode_xml_entities(source:sub(value_start, i - 1))
                end
            end
        end
    end
    return attrs
end

local function local_name(qualified_name)
    return (qualified_name:match("([^:]+)$") or qualified_name):lower()
end

-- Scan XML start tags while respecting quotes, comments, CDATA, and declarations.
local function find_start_tags(xml, wanted_local_name)
    local results = {}
    local pos, length = 1, #xml
    while pos <= length do
        local lt = xml:find("<", pos, true)
        if not lt then break end

        if xml:sub(lt, lt + 3) == "<!--" then
            local finish = xml:find("-->", lt + 4, true)
            pos = finish and finish + 3 or length + 1
        elseif xml:sub(lt, lt + 8) == "<![CDATA[" then
            local finish = xml:find("]]>", lt + 9, true)
            pos = finish and finish + 3 or length + 1
        else
            local i, quote = lt + 1, nil
            local gt
            while i <= length do
                local ch = xml:sub(i, i)
                if quote then
                    if ch == quote then quote = nil end
                elseif ch == '"' or ch == "'" then
                    quote = ch
                elseif ch == ">" then
                    gt = i
                    break
                end
                i = i + 1
            end
            if not gt then break end

            local raw = xml:sub(lt + 1, gt - 1)
            if not raw:match("^%s*[!?/]" ) then
                local qualified_name, rest = raw:match("^%s*([^%s/>]+)(.*)$")
                if qualified_name and local_name(qualified_name) == wanted_local_name then
                    results[#results + 1] = parse_attributes(rest or "")
                end
            end
            pos = gt + 1
        end
    end
    return results
end

local function decode_uri_path(path)
    return (path:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function normalize_epub_path(path)
    local parts = {}
    path = path:gsub("\\", "/")
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            if #parts > 0 then table.remove(parts) end
        elseif part ~= "." and part ~= "" then
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

local function resolve_opf_href(opf_path, href)
    if not href then return nil end
    href = href:match("^[^?#]*") or href
    href = decode_uri_path(href)
    local directory = opf_path:match("^(.*)/")
    if directory and directory ~= "" then
        return normalize_epub_path(directory .. "/" .. href)
    end
    return normalize_epub_path(href)
end

local function read_epub_spine(document)
    local container, container_err = safe_call(
        document, "getDocumentFileContent", "META-INF/container.xml")
    if type(container) ~= "string" then
        return nil, "could not read container.xml: " .. tostring(container_err)
    end

    local rootfiles = find_start_tags(container, "rootfile")
    local opf_path = rootfiles[1] and rootfiles[1]["full-path"]
    if not opf_path then
        return nil, "container.xml did not contain a rootfile full-path"
    end

    local opf, opf_err = safe_call(document, "getDocumentFileContent", opf_path)
    if type(opf) ~= "string" then
        return nil, "could not read OPF " .. opf_path .. ": " .. tostring(opf_err)
    end

    local manifest = {}
    for _, item in ipairs(find_start_tags(opf, "item")) do
        if item.id and item.href then
            manifest[item.id] = {
                path = resolve_opf_href(opf_path, item.href),
                media_type = item["media-type"],
            }
        end
    end

    local itemrefs = find_start_tags(opf, "itemref")
    if #itemrefs == 0 then
        return nil, "OPF spine contains no itemref entries"
    end

    local sections = {}
    local total_linear_bytes = 0
    local total_all_bytes = 0
    local failed_reads = 0
    for index, itemref in ipairs(itemrefs) do
        local item = manifest[itemref.idref]
        local size, read_error = 0, nil
        if item and item.path then
            local content
            content, read_error = safe_call(
                document, "getDocumentFileContent", item.path)
            if type(content) == "string" then
                size = #content
            else
                failed_reads = failed_reads + 1
            end
        else
            read_error = "manifest item missing for idref " .. tostring(itemref.idref)
            failed_reads = failed_reads + 1
        end

        local linear = itemref.linear ~= "no"
        if linear then total_linear_bytes = total_linear_bytes + size end
        total_all_bytes = total_all_bytes + size
        sections[index] = {
            index = index,
            idref = itemref.idref,
            path = item and item.path or nil,
            media_type = item and item.media_type or nil,
            linear = linear,
            bytes = size,
            read_error = read_error,
        }
    end

    return {
        opf_path = opf_path,
        opf_bytes = #opf,
        sections = sections,
        total_linear_bytes = total_linear_bytes,
        total_all_bytes = total_all_bytes,
        failed_reads = failed_reads,
    }
end

local function scan_page_fragments(document, total_pages)
    if type(total_pages) ~= "number" or total_pages < 1 then
        return nil, "invalid page count"
    end
    if total_pages > MAX_SCAN_PAGES then
        return nil, "page count " .. total_pages .. " exceeds scan cap " .. MAX_SCAN_PAGES
    end

    local map = {}
    local missing = 0
    local page_fragments = {}
    for page = 1, total_pages do
        local xpointer = safe_call(document, "getPageXPointer", page)
        local fragment = fragment_index(xpointer)
        if fragment then
            page_fragments[page] = fragment
            local entry = map[fragment]
            if not entry then
                entry = { first_page = page, last_page = page, count = 0 }
                map[fragment] = entry
            end
            entry.last_page = page
            entry.count = entry.count + 1
        else
            missing = missing + 1
        end
    end
    return map, nil, missing, page_fragments
end

local original_get_last_percent = ReaderRolling.getLastPercent
local original_on_reader_ready = ReaderRolling.onReaderReady
local original_on_page_update = ReaderRolling.onPageUpdate
local original_update_pos = ReaderRolling.updatePos
local original_footer_get_book_progress = ReaderFooter.getBookProgress
local original_footer_on_page_update = ReaderFooter.onPageUpdate
local original_on_document_partially_rerendered =
    ReaderRolling.onDocumentPartiallyRerendered
local original_on_document_rerendered =
    ReaderRolling.onDocumentRerendered

if type(original_get_last_percent) ~= "function" then
    logger.warn("[ReadestProgress] ReaderRolling:getLastPercent not found; patch not applied")
    return
end

-- Build expensive book-specific data once per rendering layout.
-- KOReader's ReaderRolling.rendering_hash changes when CRE reflows the book;
-- page count alone is NOT a sufficient cache key (two layouts can have the
-- same total page count but different page-to-spine boundaries).
local function get_total_pages(document)
    local count = document and document.info and document.info.number_of_pages
    if type(count) == "number" and count > 0 then return count end
    count = safe_call(document, "getPageCount")
    if type(count) == "number" and count > 0 then return count end
    return nil
end

local function build_state(document, total_pages, rendering_hash)
    local epub, err = read_epub_spine(document)
    if not epub then
        return nil, "EPUB package unavailable: " .. tostring(err)
    end

    if type(total_pages) ~= "number" or total_pages < 1 then
        return nil, "KOReader page count unavailable"
    end

    local page_map, scan_err, missing, page_fragments = scan_page_fragments(document, total_pages)
    if not page_map then
        return nil, "page-to-spine mapping unavailable: " .. tostring(scan_err)
    end

    -- Precompute the size of all preceding linear sections for O(1) lookups.
    -- Foliate's SectionProgress maps non-linear and non-positive-size entries to 0.
    local bytes_before = {}
    local running_total = 0
    for index, section in ipairs(epub.sections) do
        bytes_before[index] = running_total
        if section.linear and section.bytes > 0 then
            running_total = running_total + section.bytes
        end
    end
    epub.total_linear_bytes = running_total

    local state = {
        epub = epub,
        page_map = page_map,
        page_fragments = page_fragments,
        total_pages = total_pages,
        rendering_hash = rendering_hash,
        bytes_before = bytes_before,
        pages_without_fragment = missing or 0,
        -- Partial size reads intentionally remain usable: Foliate treats an
        -- unavailable/non-positive section size as zero in SectionProgress.
        mode = epub.failed_reads == 0 and "readest-weighted" or "readest-weighted-partial-sizes",
    }

    log("Override data ready: OPF=", epub.opf_path,
        "; spine_items=", #epub.sections,
        "; total_linear_bytes=", epub.total_linear_bytes,
        "; failed_resource_reads=", epub.failed_reads,
        "; pages=", total_pages,
        "; mapped_fragments=", (function()
            local n = 0
            for _ in pairs(page_map) do n = n + 1 end
            return n
        end)(),
        "; pages_without_fragment=", state.pages_without_fragment,
        "; rendering_hash=", tostring(rendering_hash),
        "; mode=", state.mode)

    if epub.total_linear_bytes <= 0 then
        return nil, "Readest SectionProgress has no positive linear section-size total"
    end
    return state
end

local function get_state(document, total_pages, rendering_hash, rolling)
    local state = states[document]

    if state and state.total_pages == total_pages
        and state.rendering_hash == rendering_hash then

        if state.native_only then
            -- Retry failed builds only after KOReader has confirmed
            -- that the rendering is ready for a fresh calculation.
            local holding = progress_hold_active(rolling, document)
            local tracking = rolling and progress_tracking[rolling]

            if holding and tracking and tracking.layout_ready then
                local now = time.monotonic()

                if not state.last_attempt_at
                    or now - state.last_attempt_at >= REBUILD_RETRY_INTERVAL then

                    states[document] = nil
                else
                    return nil, state.reason
                end
            else
                return nil, state.reason
            end
        else
            return state
        end
    end

    -- Rebuild on either a page-count change OR a CRE rendering-hash change.
    local new_state, err = build_state(document, total_pages, rendering_hash)

    if not new_state then
        states[document] = {
            native_only = true,
            reason = err,
            total_pages = total_pages,
            rendering_hash = rendering_hash,
            last_attempt_at = time.monotonic(),
        }

        return nil, err
    end

    states[document] = new_state
    return new_state
end

local function calculate_readest_fraction(rolling, requested_page)
    if not rolling or not rolling.view or rolling.view.view_mode ~= "page" then
        return nil, "Readest paginated EPUB model only applies in page view"
    end

    local document = rolling.ui and rolling.ui.document
    if not document then return nil, "reader document unavailable" end

    local page = requested_page or rolling.current_page
    if type(page) ~= "number" or page < 1 then
        return nil, "current KOReader page unavailable"
    end

    -- During KOReader's partial-rerendering phase, only some spine fragments
    -- may have been rerendered and global page numbers/mapping are explicitly
    -- considered unreliable by KOReader. Use the native fallback until its
    -- full rerender/reload completes.
    if rolling.rendering_state ~= nil then
        return nil, "KOReader document is in a partial/background rerender state"
    end

    local total_pages = get_total_pages(document)
    if not total_pages then return nil, "KOReader total page count unavailable" end

    local rendering_hash = rolling.rendering_hash
    if rendering_hash == nil then
        rendering_hash = safe_call(document, "getDocumentRenderingHash", true)
    end

    local state, state_err = get_state(
    document, total_pages, rendering_hash, rolling)
    if not state then return nil, state_err end

    -- Use the page-to-fragment map rather than the live document XPointer.
    -- ReaderFooter supplies its own pageno, which can be the position being
    -- painted even if a caller reaches this method during an update cycle.
    local fragment = state.page_fragments[page]
    if not fragment then
        local xpointer = safe_call(document, "getXPointer")
        fragment = fragment_index(xpointer)
    end
    if not fragment then return nil, "current page has no DocFragment index" end

    local section = state.epub.sections[fragment]
    local page_range = state.page_map[fragment]
    if not section then
        return nil, "current DocFragment does not match an OPF spine item"
    end
    if not page_range or page_range.count < 1 then
        return nil, "current DocFragment has no rendered page range"
    end

    -- A section should occupy one contiguous run of rendered pages. If it
    -- doesn't, we can't safely infer Foliate's page-within-section fraction.
    if page_range.count ~= page_range.last_page - page_range.first_page + 1 then
        return nil, "current section page mapping is not contiguous"
    end
    if page < page_range.first_page or page > page_range.last_page then
        return nil, "current page is outside its DocFragment page range"
    end

    local local_page = page - page_range.first_page + 1
    local section_page_count = page_range.count

    -- Foliate's paginated paginator reports:
    --   fraction = (content_page - 1) / content_page_count
    --   size     = 1 / content_page_count
    -- SectionProgress uses fraction + pageFraction, which simplifies to:
    --   effective_fraction = content_page / content_page_count
    -- KOReader supplies a different content_page_count, so the structure is
    -- identical but the within-section page fraction is renderer-dependent.
    local local_fraction = local_page / section_page_count

    local current_size = (section.linear and section.bytes > 0) and section.bytes or 0
    local before = state.bytes_before[fragment]
    if before == nil then return nil, "preceding section weights unavailable" end

    local total = state.epub.total_linear_bytes
    if type(total) ~= "number" or total <= 0 then
        return nil, "no positive linear spine byte total"
    end

    -- This is Foliate SectionProgress.getProgress(...).fraction.
    local weighted_fraction = (before + current_size * local_fraction) / total
    if type(weighted_fraction) ~= "number"
        or weighted_fraction ~= weighted_fraction
        or weighted_fraction == math.huge
        or weighted_fraction == -math.huge then
        return nil, "weighted progress calculation was not finite"
    end

    -- Guard against tiny floating point excursions only; don't round here.
    weighted_fraction = math.max(0, math.min(1, weighted_fraction))

    return weighted_fraction, nil, {
        page = page,
        total_pages = total_pages,
        fragment = fragment,
        section_path = section.path,
        section_linear = section.linear,
        section_bytes = section.bytes,
        section_first_page = page_range.first_page,
        section_last_page = page_range.last_page,
        section_page_count = section_page_count,
        local_page = local_page,
        local_fraction = local_fraction,
        total_linear_bytes = total,
        mode = state.mode,
        failed_resource_reads = state.epub.failed_reads,
    }
end

-- First attempt the current rendering's weighted calculation.
-- If unavailable during a recent invalidation, temporarily retain
-- the last successful weighted percentage instead.
local function calculate_readest_fraction_with_grace(rolling, requested_page)
    local document = rolling and rolling.ui and rolling.ui.document

    local holding, elapsed = progress_hold_active(rolling, document)
    local tracking = rolling and progress_tracking[rolling]

    -- KOReader has not yet announced a completed rendering.
    -- Do not attempt to calculate from an intermediate layout.
    if holding and tracking and not tracking.layout_ready then
        if type(tracking.last_good_fraction) == "number" then
            return tracking.last_good_fraction, nil, {
                mode = "readest-invalidation-hold",
                held_for_seconds = time.to_number(elapsed),
                fallback_reason = "waiting for KOReader rerender completion",
            }
        end

        return nil, "waiting for KOReader rerender completion"
    end

    -- Attempt a calculation against the current rendering.
    local fraction, reason, detail =
        calculate_readest_fraction(rolling, requested_page)

    if fraction ~= nil then
        remember_readest_fraction(rolling, fraction)
        return fraction, nil, detail
    end

    -- If the new calculation is still unavailable, retain the
    -- last valid percentage while the rendering hold is active.
    if holding and tracking
        and type(tracking.last_good_fraction) == "number" then

        return tracking.last_good_fraction, nil, {
            mode = "readest-invalidation-hold",
            held_for_seconds = time.to_number(elapsed),
            fallback_reason = reason,
        }
    end

    return nil, reason, detail
end

local function get_readest_page_pair_fallback(rolling)
    -- Do not use page-pair fallback while CRE is in partial rerendering:
    -- KOReader documents that total page count may be stale in that state.
    if rolling and rolling.rendering_state ~= nil then return nil end

    -- Readest's formatProgressPercent falls back to formatProgress(current,
    -- total), which computes (current + 1) / total. KOReader's current_page is
    -- one-based, so this is the same page-pair fraction.
    if not rolling or not rolling.view or rolling.view.view_mode ~= "page" then
        return nil
    end
    local document = rolling.ui and rolling.ui.document
    local page = rolling.current_page
    local total_pages = document and get_total_pages(document)
    if type(page) ~= "number" or type(total_pages) ~= "number"
        or page < 1 or total_pages < 1 then
        return nil
    end
    return math.max(0, math.min(1, page / total_pages))
end

local function get_native_fraction(self, ...)
    return original_get_last_percent(self, ...)
end

-- KOReader event: entering partial rerendering.
-- This is the authoritative signal that the current document
-- is temporarily in its degraded rendering state.
ReaderRolling.onDocumentPartiallyRerendered =
    function(self, first_partial_rerender, ...)

        local result

        if type(original_on_document_partially_rerendered) == "function" then
            result = original_on_document_partially_rerendered(
                self, first_partial_rerender, ...)
        end

        if first_partial_rerender then
            local document = self.ui and self.ui.document

            if document then
                local tracking = begin_progress_hold(self, document)

                tracking.awaiting_full_rerender = true
                tracking.layout_ready = false

                log("KOReader PARTIAL RERENDER STARTED ; "
                    .. "retained_fraction=",
                    tracking.last_good_fraction
                        and string.format("%.4f%%",
                            tracking.last_good_fraction * 100)
                        or "none")
            end
        end

        return result
    end

-- KOReader event: a normal full rerender has completed.
-- Allow the new weighted calculation to be attempted.
ReaderRolling.onDocumentRerendered =
    function(self, ...)

        local result

        if type(original_on_document_rerendered) == "function" then
            result = original_on_document_rerendered(self, ...)
        end

        local document = self.ui and self.ui.document
        local tracking = progress_tracking[self]

        if document and tracking
            and tracking.document == document
            and tracking.hold_active
            and self.rendering_state == nil then

            tracking.awaiting_full_rerender = false
            tracking.layout_ready = true

            log("KOReader FULL RERENDER COMPLETE ; "
                .. "attempting fresh Readest calculation")
        end

        return result
    end

-- The shared reader API: every caller now receives the weighted EPUB fraction.
-- All physical page numbers, XPointers, navigation and last-progress values are
-- left unchanged. Non-EPUBs/unsupported cases retain the stock calculation.
function ReaderRolling:getLastPercent(...)
    local fraction = calculate_readest_fraction_with_grace(self)
    if fraction ~= nil then
        return fraction
    end

    -- Readest's own fallback when its continuous fraction is unavailable.
    fraction = get_readest_page_pair_fallback(self)
    if fraction ~= nil then
        return fraction
    end

    -- Final safety net: preserve KOReader's native behavior (notably scroll mode).
    return get_native_fraction(self, ...)
end

-- Keep KOReader's built-in visual progress in sync with the same calculation.
-- ReaderFooter:getBookProgress() is a separate native page/pages calculation; its
-- result populates footer.percent_finished, which drives both the percentage text
-- and the whole-book progress bar.
if type(original_footer_get_book_progress) == "function" then
    function ReaderFooter:getBookProgress(...)
        local rolling = self.ui and self.ui.rolling
        local document = self.ui and self.ui.document

        local hidden_flows = document
            and safe_call(document, "hasHiddenFlows")

        local eligible = rolling
            and rolling.view
            and rolling.view.view_mode == "page"
            and document
            and not hidden_flows
            and type(self.pageno) == "number"
            and type(self.pages) == "number"
            and self.pages > 0

        if eligible then
            local fraction, reason, detail =
                calculate_readest_fraction_with_grace(
                    rolling, self.pageno)

            if fraction ~= nil then
                log("FOOTER PROGRESS ; source=readest",
                    "; page=", self.pageno,
                    "; pages=", self.pages,
                    "; fraction=", string.format("%.4f%%", fraction * 100),
                    "; mode=", detail and detail.mode or "unknown")

                return fraction
            end

            -- Existing page-pair fallback.
            if rolling.rendering_state == nil and self.pageno >= 1 then
                local fallback = math.max(
                    0, math.min(1, self.pageno / self.pages))

                log("FOOTER PROGRESS ; source=page-pair",
                    "; page=", self.pageno,
                    "; pages=", self.pages,
                    "; fraction=", string.format("%.4f%%", fallback * 100),
                    "; reason=", tostring(reason))

                return fallback
            end

            log("FOOTER PROGRESS ; source=native",
                "; reason=", tostring(reason))
        else
            log("FOOTER PROGRESS ; source=native",
                "; eligible=false",
                "; rolling=", tostring(rolling ~= nil),
                "; hidden_flows=", tostring(hidden_flows),
                "; pageno=", tostring(self.pageno),
                "; pages=", tostring(self.pages),
                "; document_pages=",
                tostring(document and get_total_pages(document)))
        end

        local native = original_footer_get_book_progress(self, ...)

        log("FOOTER PROGRESS ; native_result=",
            type(native) == "number"
                and string.format("%.4f%%", native * 100)
                or tostring(native))

        return native
    end
end

-- Diagnose what the actual footer stores after each page update.
if type(original_footer_on_page_update) == "function" then
    ReaderFooter.onPageUpdate = function(self, pageno, ...)
        local result = original_footer_on_page_update(
            self, pageno, ...)

        log("FOOTER PAGE UPDATE",
            "; pageno=", tostring(self.pageno),
            "; pages=", tostring(self.pages),
            "; document_pages=",
                tostring(self.ui and self.ui.document
                    and get_total_pages(self.ui.document)),
            "; percent_finished=",
                type(self.percent_finished) == "number"
                    and string.format("%.4f%%",
                        self.percent_finished * 100)
                    or tostring(self.percent_finished),
            "; displayed_precision=",
                tostring(self.settings.progress_pct_format))

        return result
    end
end

-- Development logging: compare the native and adjusted numbers as pages turn.
-- Set this false after validating the patch on several books.
local LOG_EACH_PAGE = true
local last_logged_page = setmetatable({}, { __mode = "k" })
local fallback_logged = setmetatable({}, { __mode = "k" })

-- KOReader calls updatePos() after changes that may alter pagination (font,
-- margins, line spacing, view dimensions, visible-page count, hidden flows, etc.).
-- Its own implementation compares getDocumentRenderingHash(true) with
-- ReaderRolling.rendering_hash. Mirror that exact trigger so our page-to-spine
-- map is discarded before the core emits PageUpdate/DocumentRerendered.
if type(original_update_pos) == "function" then
    ReaderRolling.updatePos = function(self, force, ...)
        local document = self.ui and self.ui.document
        local old_hash = self.rendering_hash
        local new_hash = document and safe_call(
            document, "getDocumentRenderingHash", true) or nil
        local invalidating = force == true
            or (new_hash ~= nil and new_hash ~= old_hash)

        if document and invalidating then
            -- Determine whether an earlier invalidation is still pending.
            -- Never overwrite a retained value with an intermediate layout.
            local already_holding = progress_hold_active(self, document)

            if not already_holding then
                -- Capture the last good calculation using the old mapping,
                -- before throwing away the old rendering cache.
                local cached_state = states[document]
                local pages_before = get_total_pages(document)

                if old_hash ~= nil
                    and cached_state
                    and not cached_state.native_only
                    and cached_state.rendering_hash == old_hash
                    and cached_state.total_pages == pages_before then

                    local previous_fraction = calculate_readest_fraction(self)

                    if previous_fraction ~= nil then
                        remember_readest_fraction(self, previous_fraction)
                    end
                end
            end

            -- Start or continue the hold.
            local tracking = begin_progress_hold(self, document)

            -- Invalidate the old rendering data.
            states[document] = nil
            last_logged_page[document] = nil
            fallback_logged[document] = nil

            log("RENDER CACHE INVALIDATED ; old_hash=", tostring(old_hash),
                "; new_hash=", tostring(new_hash),
                "; forced=", tostring(force == true),
                "; lifecycle_hold=true",
                "; retained_fraction=", tracking.last_good_fraction
                    and string.format("%.4f%%",
                        tracking.last_good_fraction * 100)
                    or "none")

        end

        local result = original_update_pos(self, force, ...)

        if document and invalidating then
            local tracking = progress_tracking[self]

            -- Also verify the state directly. This protects us if KOReader
            -- is already in a partial rerender cycle and does not emit
            -- another first-partial event.
            if tracking and tracking.document == document
                and self.rendering_state ~= nil then

                tracking.awaiting_full_rerender = true
                tracking.layout_ready = false
            end
        end

        if document and invalidating then
            log("RENDER UPDATE COMPLETE ; rendering_hash=", tostring(self.rendering_hash),
                "; pages=", tostring(get_total_pages(document)),
                "; partial_state=", tostring(self.rendering_state ~= nil))
        end
        return result
    end
end

if type(original_on_page_update) == "function" then
    ReaderRolling.onPageUpdate = function(self, new_page, ...)
        local result = original_on_page_update(self, new_page, ...)
        if LOG_EACH_PAGE then
            local document = self.ui and self.ui.document
            if document and last_logged_page[document] ~= self.current_page then
                last_logged_page[document] = self.current_page
                local adjusted, reason, detail =
    calculate_readest_fraction_with_grace(self)
                local mode
                if adjusted ~= nil then
                    mode = detail.mode
                else
                    adjusted = get_readest_page_pair_fallback(self)
                    if adjusted ~= nil then
                        mode = "readest-page-pair-fallback"
                    else
                        mode = "koreader-native-fallback"
                    end
                end
                if adjusted ~= nil then
                    local native = original_get_last_percent(self)
                    local section_info = detail and detail.fragment and (
                        "; fragment=" .. tostring(detail.fragment)
                        .. "; section=" .. tostring(detail.section_path)
                        .. "; local_page=" .. tostring(detail.local_page)
                        .. "/" .. tostring(detail.section_page_count)
                    ) or ""

                    local hold_info = detail and detail.mode == "readest-invalidation-hold"
                        and "; held_for=" .. string.format(
                            "%.2fs", detail.held_for_seconds or 0)
                        or ""
                    log("ACTIVE ; page=", self.current_page, "/", get_total_pages(document),
                        section_info,
                        hold_info,
                        "; native=", type(native) == "number"
                            and string.format("%.4f%%", native * 100) or "n/a",
                        "; readest=", string.format("%.4f%%", adjusted * 100),
                        "; delta=", type(native) == "number"
                            and string.format("%+.4f pp", (adjusted - native) * 100) or "n/a",
                        "; mode=", mode)
                elseif fallback_logged[document] ~= reason then
                    fallback_logged[document] = reason
                    log("NATIVE FALLBACK ; reason=", tostring(reason))
                end
            end
        end
        return result
    end
end

if type(original_on_reader_ready) == "function" then
    ReaderRolling.onReaderReady = function(self, ...)
        local document = self.ui and self.ui.document

        progress_tracking[self] = nil

        if document then
            states[document] = nil
            last_logged_page[document] = nil
            fallback_logged[document] = nil
        end
        return original_on_reader_ready(self, ...)
    end
end

log("ACTIVE override installed: weighted Readest EPUB progress; "
    .. "KOReader rerender-event progress retention; "
    .. "500ms transient cache rebuild retries; "
    .. "30s unconfirmed-rerender safety timeout; "
    .. "page-pair then native fallbacks.")