"""Error messages in the app's language.

The app runs engine commands with AFTERTAKE_LANG set to its language (ko, en, ja, zh-Hans); the AI and the CLI
get Korean. Only messages the app can show are here: the Korean text is the key, `{name}` fields are filled in.
What the engine writes into project files carries a key and arguments instead (checkup `msg`, stems `why_key`),
so the app can show it in any language later.
"""
from __future__ import annotations

import os

TABLE: dict[str, dict[str, str]] = {
    "마커가 없어요: {id}": {
        "en": "No such marker: {id}",
        "ja": "マーカーが見つかりません: {id}",
        "zh-Hans": "找不到这个标记：{id}",
    },
    "켜진 이펙트가 없어요.": {
        "en": "No effects are on.",
        "ja": "オンのエフェクトがありません。",
        "zh-Hans": "没有打开的效果器。",
    },
    "{name} 스템은 원곡과 잘 맞지 않아 듣기 전용이에요. 곡 전체에서 수정해 주세요.": {
        "en": "The {name} part does not match the song well enough, so it is for listening only. Fix the whole song instead.",
        "ja": "{name}の音は原曲とよく合わないため、聴くだけに使います。曲全体で直してください。",
        "zh-Hans": "{name}的声音和原曲对不太上，只能用来听。请在整首歌上修。",
    },
    "스템에서는 클릭 제거, 디에서, 쇳소리 제거만 쓸 수 있어요. 그중 하나를 켜 주세요.": {
        "en": "On a stem only Declick, De-esser and De-shimmer work. Turn one of them on.",
        "ja": "ステムではデクリック、ディエッサー、金属音除去だけ使えます。どれかをオンにしてください。",
        "zh-Hans": "分轨上只能用去咔嗒声、去齿音和去金属声。请打开其中一个。",
    },
    "이 구간에는 이 스템 소리가 거의 없어 여기서 수정할 수 없어요": {
        "en": "This instrument is almost silent here, so it cannot be fixed here",
        "ja": "この位置ではこの楽器の音がほとんどないので、直せません",
        "zh-Hans": "这里几乎没有这个乐器的声音，所以没法在它上面修",
    },
    "이 구간에서는 이 스템이 원곡과 달라 스템에서만 수정하면 어긋나요. 곡 전체에서 수정해 주세요": {
        "en": "Here this instrument sounds different from the song, so fixing only this spot would come out wrong. Fix the whole song",
        "ja": "ここではこの楽器の音が原曲と違うので、ここだけ直すとずれます。曲全体で直してください",
        "zh-Hans": "这里这个乐器的声音和原曲不一样，只修它会修偏。请在整首歌上修",
    },
    "{max}초보다 긴 마커는 비슷한 곳 찾기를 할 수 없어요. 더 짧게 지정해 주세요": {
        "en": "Similar spots can only be found for markers shorter than {max} s. Make it shorter",
        "ja": "{max}秒より長いマークでは、まだ似た箇所を探せません。短くマークし直してください",
        "zh-Hans": "长于 {max} 秒的标记还不能找相似的地方。请标短一点",
    },
    "마커 구간에서 두드러진 소리를 찾지 못했어요. 소리가 나는 위치로 마커를 옮겨 주세요": {
        "en": "Nothing stands out in this marker. Move it onto the sound",
        "ja": "マークした箇所で目立つ音が見つかりませんでした。音が鳴っている所をマークし直してください",
        "zh-Hans": "标记里没找到突出的声音。请在发声的位置重新标记",
    },
    "이 프로젝트에는 스템이 없어요.": {
        "en": "This project has no instrument parts (stems).",
        "ja": "このプロジェクトには楽器別の音（ステム）がありません。",
        "zh-Hans": "这个项目没有分轨。",
    },
    "스템이 없어요: {part} (있는 것: {have})": {
        "en": "No such part: {part} (there are: {have})",
        "ja": "そのステムはありません: {part}（あるもの: {have}）",
        "zh-Hans": "没有这个分轨：{part}（现有：{have}）",
    },
    "곡이 너무 짧아 점검할 수 없어요.": {
        "en": "The song is too short to check.",
        "ja": "曲が短すぎてチェックできません。",
        "zh-Hans": "歌曲太短，无法检查。",
    },
    "오디오 정보를 읽지 못했어요: {path}": {
        "en": "Could not read the audio info: {path}",
        "ja": "オーディオ情報を読めませんでした: {path}",
        "zh-Hans": "无法读取音频信息：{path}",
    },
    "프로젝트가 아니에요: {path}": {
        "en": "Not a project: {path}",
        "ja": "プロジェクトではありません: {path}",
        "zh-Hans": "不是项目：{path}",
    },
    "프로젝트를 찾지 못했어요: {name}": {
        "en": "Project not found: {name}",
        "ja": "プロジェクトが見つかりません: {name}",
        "zh-Hans": "找不到项目：{name}",
    },
    "여러 프로젝트가 해당돼요: {names}": {
        "en": "More than one project matches: {names}",
        "ja": "複数のプロジェクトが該当します: {names}",
        "zh-Hans": "有多个项目符合：{names}",
    },
    "곡 폴더가 아니에요(song.md 없음): {path}": {
        "en": "Not a song folder (no song.md): {path}",
        "ja": "曲フォルダではありません（song.md がありません）: {path}",
        "zh-Hans": "不是歌曲文件夹（没有 song.md）：{path}",
    },
    "오디오가 아직 없어요: {path}": {
        "en": "No audio yet: {path}",
        "ja": "まだオーディオがありません: {path}",
        "zh-Hans": "还没有音频：{path}",
    },
    "이미 있는 프로젝트예요: {path} (다시 가져오려면 --force. 마커와 수정본은 남겨요)": {
        "en": "The project already exists: {path} (use --force to import again; markers and fixes are kept)",
        "ja": "プロジェクトはすでにあります: {path}（もう一度取り込むには --force。マークと修正版は残ります）",
        "zh-Hans": "项目已存在：{path}（要重新导入请用 --force，标记和修复版会保留）",
    },
    "음량을 재지 못했어요.": {
        "en": "Could not measure the loudness.",
        "ja": "音量を測れませんでした。",
        "zh-Hans": "没能测量响度。",
    },
    "마커 {n}의 수정본은 지금 없는(또는 다시 만든) 수정본 위에 곡 전체 길이로 만들어져서 그 수정만 떼어 낼 수 없어요. 다시 만들거나 다른 수정본을 선택해 주세요.": {
        "en": "Marker {n}'s fixed version was made full length on a fixed version that is gone (or was made again), so its own change cannot be taken apart. Make it again or choose another fixed version.",
        "ja": "マーカー{n}の修正版は、今はない（または作り直した）修正版の上に曲全体の長さで作られたため、その修正だけを取り出せません。作り直すか、別の修正版を選んでください。",
        "zh-Hans": "标记 {n} 的修复版是在一个已经不在（或重新做过）的修复版上按整首长度做的，没法单独取出它的修改。请重新做，或选择别的修复版。",
    },
    "폴더가 없어요: {path}": {
        "en": "No such folder: {path}",
        "ja": "フォルダがありません: {path}",
        "zh-Hans": "找不到文件夹：{path}",
    },
}

LANGS = ("en", "ja", "zh-Hans")


def lang() -> str:
    """The app's language for this command: ko unless AFTERTAKE_LANG names one we have (zh-Hans-CN → zh-Hans)."""
    want = os.environ.get("AFTERTAKE_LANG", "ko")
    for code in LANGS:
        if want == code or want.startswith(code + "-") or (code == "zh-Hans" and want.startswith("zh")):
            return code
    return "ko"


def t(korean: str, **fields) -> str:
    """The message in the app's language, with its fields filled in."""
    template = TABLE.get(korean, {}).get(lang(), korean)
    return template.format(**fields)
