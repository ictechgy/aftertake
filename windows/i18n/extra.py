"""Text only the Windows app shows: key (Korean) -> (en, ja, zh-Hans).

The words the two apps share live in app/Localizable.xcstrings (through app/translations.py) and are read
from there by scripts/export-winui-strings.py; nothing of that is repeated here. Add an entry here only for
a string that has no place in the Mac app (a Windows-only setting, an installer message).

Same rules as app/translations.py: keep the key's placeholders (%@, %lld, %.1f, ...), use positional ones
(%1$@, %2$@) when a language needs another order, and write the same text four times for a symbol or a name
that is the same in every language. A key that is already in the catalogue is refused.
"""

T: "dict[str, tuple[str, str, str]]" = {
    # 발매 전 점검표 and the codec rows: Windows has no Apple AAC encoder, so the engine's Apple Music preview is
    # FFmpeg's `aac`, an approximation (the Mac app's own sentence says "이 Mac에").
    "Apple Music처럼 AAC 256kbps로 압축했어요. Windows에는 Apple 인코더가 없어 FFmpeg 인코더로 비슷하게 만들었어요. Apple Music에서 들리는 소리와 조금 다를 수 있어요": (
        "Compressed to AAC 256 kbps as for Apple Music. Windows has no Apple encoder, so FFmpeg’s made a close "
        "approximation. It may sound slightly different from Apple Music",
        "Apple Music と同じく AAC 256kbps に圧縮しました。Windows には Apple のエンコーダがないので FFmpeg のもので"
        "近い音を作りました。Apple Music で聴く音と少し違うことがあります",
        "和 Apple Music 一样压缩成 AAC 256kbps。Windows 没有 Apple 编码器，所以用 FFmpeg 的做了近似版本。"
        "可能和 Apple Music 里听到的略有不同",
    ),
    # WinUI compares peak envelopes until sample-level diff data exists (dB stays hidden).
    "피크 비교": ("Peak compare", "ピーク比較", "峰值比较"),
}
