"""Text only the Windows app shows: key (Korean) -> (en, ja, zh-Hans).

The words the two apps share live in app/Localizable.xcstrings (through app/translations.py) and are read
from there by scripts/export-winui-strings.py; nothing of that is repeated here. Add an entry here only for
a string that has no place in the Mac app (a Windows-only setting, an installer message).

Same rules as app/translations.py: keep the key's placeholders (%@, %lld, %.1f, ...), use positional ones
(%1$@, %2$@) when a language needs another order, and write the same text four times for a symbol or a name
that is the same in every language. A key that is already in the catalogue is refused.
"""

T: "dict[str, tuple[str, str, str]]" = {
}
