import Foundation

extension AppModel {
    // MARK: words

    func word(at t: Double) -> FlatWord? { words.first { $0.s <= t && t < $0.e } }
    func lineSpan(at t: Double) -> LineSpan? { lineSpans.first { $0.s <= t && t < $0.e } }

    func playWord(_ w: FlatWord) {
        selectedMarkID = nil
        selection = w.s...w.e
        selectionBand = nil
        cursor = w.s
        player?.seek(w.s, loop: w.s...w.e)   // place and loop in one step
        looping = true
        if !(player?.isPlaying ?? false) { togglePlay() }
        selectionChanged()
    }

    func reveal(_ t: Double) { revealRequest = (t, revealRequest.serial + 1) }
    func zoom(_ c: ZoomCommand) { zoomRequest = (c, zoomRequest.serial + 1) }

    /// 처음으로 (Home): the play position back to 0:00, and the timeline scrolled there at the same zoom. Like any
    /// move outside a loop, it ends the loop.
    func goToStart() {
        seek(0)
        zoom(.start)
    }

    func nudgeLyrics(_ delta: Double) {
        guard meta != nil else { return }
        lyricsOffset = (lyricsOffset + delta).rounded(toPlaces: 3)
        writeSettings()
        rebuildWords()
        status = String(format: String(localized: "가사 오프셋 %+.2f초"), lyricsOffset)
    }

    func resetLyricsOffset() { nudgeLyrics(-lyricsOffset) }

    @discardableResult
    func writeSettings() -> Bool {
        var settings = AppSettingsFile(lyrics_offset: lyricsOffset,
                                     dismissed_suggestions: dismissedSuggestions.isEmpty ? nil : dismissedSuggestions.sorted(),
                                     dismissed_findings: dismissedFindings.isEmpty ? nil : dismissedFindings.sorted(),
                                     archived_candidates: archived.isEmpty ? nil : archived.sorted(),
                                     master: masterSettings.normalized() == MasterSettings() ? nil : masterSettings)
        settings.linked_beat = sentBeat
        let saved = files?.write(settings, "app.json") == true
        linkServer?.broadcastChange(slug: files?.root.lastPathComponent)
        return saved
    }
}
