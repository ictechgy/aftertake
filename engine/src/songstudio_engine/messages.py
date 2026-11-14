"""Error messages in the app's language.

The app runs engine commands with SONGSTUDIO_LANG set to its language (ko, en, ja, zh-Hans); the AI and the CLI
get Korean. Only messages the app can show are here: the Korean text is the key, `{name}` fields are filled in.
What the engine writes into project files carries a key and arguments instead (checkup `msg`, stems `why_key`),
so the app can show it in any language later.
"""
from __future__ import annotations

import os

TABLE: dict[str, dict[str, str]] = {
    "짚은 곳이 없습니다: {id}": {
        "en": "No such mark: {id}",
        "ja": "マークが見つかりません: {id}",
        "zh-Hans": "找不到这个标记：{id}",
    },
    "켜진 카드가 없습니다.": {
        "en": "No cards are on.",
        "ja": "オンになっているカードがありません。",
        "zh-Hans": "没有打开的卡片。",
    },
    "{name} 소리는 원곡과 잘 맞지 않아 듣기에만 써요. 곡 전체로 고쳐 주세요.": {
        "en": "The {name} part does not match the song well enough, so it is for listening only. Fix the whole song instead.",
        "ja": "{name}の音は原曲とよく合わないため、聴くだけに使います。曲全体で直してください。",
        "zh-Hans": "{name}的声音和原曲对不太上，只能用来听。请在整首歌上修。",
    },
    "한 악기에서는 클릭·칙, 치찰음, 쉬머 카드만 써요. 그중 하나를 켜 주세요.": {
        "en": "On a single instrument, only the Click, Sibilance and Shimmer cards work. Turn one of them on.",
        "ja": "ひとつの楽器では、クリック、歯擦音、金属音のカードだけ使えます。どれかをオンにしてください。",
        "zh-Hans": "单个乐器上只能用咔嗒声、齿音和金属声卡片。请打开其中一张。",
    },
    "이 자리에서는 이 악기 소리가 거의 없어서 여기서 고칠 수 없어요": {
        "en": "This instrument is almost silent here, so it cannot be fixed here",
        "ja": "この位置ではこの楽器の音がほとんどないので、直せません",
        "zh-Hans": "这里几乎没有这个乐器的声音，所以没法在它上面修",
    },
    "이 자리에서는 이 악기 소리가 원곡과 달라서, 여기서만 고치면 빗나가요. 곡 전체로 고쳐 주세요": {
        "en": "Here this instrument sounds different from the song, so fixing only this spot would come out wrong. Fix the whole song",
        "ja": "ここではこの楽器の音が原曲と違うので、ここだけ直すとずれます。曲全体で直してください",
        "zh-Hans": "这里这个乐器的声音和原曲不一样，只修它会修偏。请在整首歌上修",
    },
    "{max}초보다 긴 표시는 아직 비슷한 곳을 찾지 못해요. 짧게 다시 짚어 주세요": {
        "en": "Similar spots can only be found for marks shorter than {max} s. Mark a shorter spot",
        "ja": "{max}秒より長いマークでは、まだ似た箇所を探せません。短くマークし直してください",
        "zh-Hans": "长于 {max} 秒的标记还不能找相似的地方。请标短一点",
    },
    "짚은 곳에서 두드러진 소리를 찾지 못했어요. 소리가 나는 자리에 다시 짚어 주세요": {
        "en": "Nothing stands out in this mark. Mark the spot where the sound plays",
        "ja": "マークした箇所で目立つ音が見つかりませんでした。音が鳴っている所をマークし直してください",
        "zh-Hans": "标记里没找到突出的声音。请在发声的位置重新标记",
    },
    "이 프로젝트에는 악기별 소리(스템)가 없습니다.": {
        "en": "This project has no instrument parts (stems).",
        "ja": "このプロジェクトには楽器別の音（ステム）がありません。",
        "zh-Hans": "这个项目没有分轨。",
    },
    "스템이 없습니다: {part} (있는 것: {have})": {
        "en": "No such part: {part} (there are: {have})",
        "ja": "そのステムはありません: {part}（あるもの: {have}）",
        "zh-Hans": "没有这个分轨：{part}（现有：{have}）",
    },
    "곡이 너무 짧아 점검할 수 없습니다.": {
        "en": "The song is too short to check.",
        "ja": "曲が短すぎてチェックできません。",
        "zh-Hans": "歌曲太短，无法检查。",
    },
    "오디오 정보를 읽지 못했습니다: {path}": {
        "en": "Could not read the audio info: {path}",
        "ja": "オーディオ情報を読めませんでした: {path}",
        "zh-Hans": "无法读取音频信息：{path}",
    },
    "프로젝트가 아닙니다: {path}": {
        "en": "Not a project: {path}",
        "ja": "プロジェクトではありません: {path}",
        "zh-Hans": "不是项目：{path}",
    },
    "프로젝트를 찾지 못했습니다: {name}": {
        "en": "Project not found: {name}",
        "ja": "プロジェクトが見つかりません: {name}",
        "zh-Hans": "找不到项目：{name}",
    },
    "여러 프로젝트가 맞습니다: {names}": {
        "en": "More than one project matches: {names}",
        "ja": "複数のプロジェクトが該当します: {names}",
        "zh-Hans": "有多个项目符合：{names}",
    },
    "songpipe 곡 폴더가 아닙니다(song.md 없음): {path}": {
        "en": "Not a songpipe song folder (no song.md): {path}",
        "ja": "songpipe の曲フォルダではありません（song.md がありません）: {path}",
        "zh-Hans": "不是 songpipe 歌曲文件夹（没有 song.md）：{path}",
    },
    "오디오가 아직 없습니다: {path}": {
        "en": "No audio yet: {path}",
        "ja": "まだオーディオがありません: {path}",
        "zh-Hans": "还没有音频：{path}",
    },
    "이미 있는 프로젝트입니다: {path} (다시 가져오려면 --force. 짚은 표시와 후보는 남깁니다)": {
        "en": "The project already exists: {path} (use --force to import again; marks and fixes are kept)",
        "ja": "プロジェクトはすでにあります: {path}（もう一度取り込むには --force。マークと修正版は残ります）",
        "zh-Hans": "项目已存在：{path}（要重新导入请用 --force，标记和修复版会保留）",
    },
}

LANGS = ("en", "ja", "zh-Hans")


def lang() -> str:
    """The app's language for this command: ko unless SONGSTUDIO_LANG names one we have (zh-Hans-CN → zh-Hans)."""
    want = os.environ.get("SONGSTUDIO_LANG", "ko")
    for code in LANGS:
        if want == code or want.startswith(code + "-") or (code == "zh-Hans" and want.startswith("zh")):
            return code
    return "ko"


def t(korean: str, **fields) -> str:
    """The message in the app's language, with its fields filled in."""
    template = TABLE.get(korean, {}).get(lang(), korean)
    return template.format(**fields)
