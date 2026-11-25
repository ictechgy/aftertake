"""Error messages in the app's language.

The app runs engine commands with AFTERTAKE_LANG set to its language (ko, en, ja, zh-Hans); the AI and the CLI
get Korean. Only messages the app can show are here: the Korean text is the key, `{name}` fields are filled in.
What the engine writes into project files carries a key and arguments instead (checkup `msg`, stems `why_key`),
so the app can show it in any language later.
"""
from __future__ import annotations

import os

TABLE: dict[str, dict[str, str]] = {
    "비트 프로젝트예요. get_beat으로 읽어 주세요: {slug}": {
        "en": "This is a beat project. Read it with get_beat: {slug}",
        "ja": "ビートのプロジェクトです。get_beat で読んでください: {slug}",
        "zh-Hans": "这是节拍项目。请用 get_beat 读取: {slug}",
    },
    "비트 프로젝트가 아니에요: {slug}": {
        "en": "Not a beat project: {slug}",
        "ja": "ビートのプロジェクトではありません: {slug}",
        "zh-Hans": "不是节拍项目: {slug}",
    },
    "이 이름은 비트 프로젝트가 쓰고 있어요: {path} (다른 이름으로 가져오세요)": {
        "en": "A beat project uses this name: {path} (import under another name)",
        "ja": "この名前はビートのプロジェクトが使っています: {path}（別の名前で取り込んでください）",
        "zh-Hans": "这个名称已被节拍项目使用：{path}（请用其他名称导入）",
    },
    "beat.json을 읽지 못했어요: {slug}": {
        "en": "Couldn't read beat.json: {slug}",
        "ja": "beat.json を読めませんでした: {slug}",
        "zh-Hans": "无法读取 beat.json：{slug}",
    },
    "beat.json이 아직 없어요: {slug}": {
        "en": "There is no beat.json yet: {slug}",
        "ja": "beat.json がまだありません: {slug}",
        "zh-Hans": "还没有 beat.json: {slug}",
    },
    "모르는 카드입니다: {kind} ({cards} 중 하나)": {
        "en": "Unknown effect: {kind} (one of {cards})",
        "ja": "不明なエフェクトです: {kind}（{cards} のどれか）",
        "zh-Hans": "未知的效果: {kind}（{cards} 之一）",
    },
    "같은 카드가 두 번 있습니다: {kind}": {
        "en": "The same effect appears twice: {kind}",
        "ja": "同じエフェクトが2回あります: {kind}",
        "zh-Hans": "同一个效果出现了两次: {kind}",
    },
    "{name} 세기는 0~1입니다: {amount}": {
        "en": "The strength of {name} is 0-1: {amount}",
        "ja": "{name} の強さは0〜1です: {amount}",
        "zh-Hans": "{name} 的强度是 0~1: {amount}",
    },
    "기준만큼 줄이기의 기준은 near(앞뒤) 또는 repeat(다른 반복)입니다: {ref}": {
        "en": "The reference of Reduce to reference is near (before/after) or repeat (another repeat): {ref}",
        "ja": "基準まで下げるの基準は near（前後）か repeat（別の繰り返し）です: {ref}",
        "zh-Hans": "降到参照的参照是 near（前后）或 repeat（另一处重复）: {ref}",
    },
    "다른 반복까지의 거리(offset)는 0.5초 이상이어야 합니다: {offset}": {
        "en": "The distance to the other repeat (offset) must be at least 0.5 seconds: {offset}",
        "ja": "別の繰り返しまでの距離（offset）は0.5秒以上にしてください: {offset}",
        "zh-Hans": "到另一处重复的距离（offset）至少要 0.5 秒: {offset}",
    },
    "스템에서는 클릭 제거, 디에서, 쇳소리 제거만 쓸 수 있어요. 다른 이펙트({names})는 끄거나 곡 전체에서 고쳐 주세요.": {
        "en": "On a stem only Declick, De-esser and De-shimmer work. Turn the other effects ({names}) off, or fix it on the whole song.",
        "ja": "ステムではデクリック、ディエッサー、金属音除去だけ使えます。ほかのエフェクト（{names}）はオフにするか、曲全体で直してください。",
        "zh-Hans": "分轨上只能用去咔嗒声、去齿音和去金属声。请关掉其他效果（{names}），或在整首歌上修。",
    },
    "이 마커에서 고정음을 찾지 못했어요. 그 높이에 네모를 그려 대역 마커를 만들거나 1초보다 짧은 마커에서 찾아 주세요.": {
        "en": "No steady tone found in this marker. Draw a box at its pitch to make a band marker, or search from a marker shorter than 1 second.",
        "ja": "このマーカーで持続音が見つかりませんでした。その高さに四角を描いて帯域のマーカーを作るか、1秒より短いマーカーで探してください。",
        "zh-Hans": "这个标记里没找到持续音。请在那个高度画个方框做成频段标记，或在短于 1 秒的标记上查找。",
    },
    "기준으로 쓸 다른 반복을 저절로 고르지 못했어요. 다른 반복 목록에서 하나를 고르거나 기준을 앞뒤로 바꿔 주세요.": {
        "en": "No other repeat could be picked as the reference automatically. Choose one from the list of repeats, or switch the reference to before/after.",
        "ja": "基準にする別の繰り返しを自動で選べませんでした。繰り返しの一覧から選ぶか、基準を前後にしてください。",
        "zh-Hans": "没能自动选出作参照的另一处重复。请从重复列表里选一处，或把参照改成前后。",
    },
    "기준으로 고른 다른 반복이 곡 밖으로 나가요. 다른 반복을 골라 주세요.": {
        "en": "The chosen repeat runs past the song. Choose another repeat.",
        "ja": "基準にした繰り返しが曲の外に出ます。別の繰り返しを選んでください。",
        "zh-Hans": "选作参照的重复超出了歌曲范围。请换一处重复。",
    },
    "앞뒤와 견주려면 대역이 있어야 해요. 스펙트로그램에 네모를 그려 대역 마커를 새로 만들거나 기준을 다른 반복으로 바꿔 주세요.": {
        "en": "Comparing with before/after needs a band. Draw a box on the spectrogram to make a new band marker, or switch the reference to another repeat.",
        "ja": "前後と比べるには帯域が必要です。スペクトログラムに四角を描いて帯域のマーカーを新しく作るか、基準を別の繰り返しにしてください。",
        "zh-Hans": "和前后比较需要频段。请在频谱图上画个方框新建频段标记，或把参照改成另一处重复。",
    },
    "마커 앞뒤가 비어 있거나 너무 조용해 견줄 수 없어요. 기준을 다른 반복으로 바꾸거나 마커를 옮겨 주세요.": {
        "en": "Before and after the marker are empty or too quiet to compare with. Switch the reference to another repeat, or move the marker.",
        "ja": "マーカーの前後が空いているか静かすぎて比べられません。基準を別の繰り返しにするか、マーカーを動かしてください。",
        "zh-Hans": "标记前后是空的或太安静，没法比较。请把参照改成另一处重复，或移动标记。",
    },
    "이 마커는 음높이를 몰라 배음만 고칠 수 없어요. 음표에서 음을 골라 마커를 만들거나 배음 사이로 바꿔 주세요.": {
        "en": "This marker has no known pitch, so partials only can't be used. Make the marker from a note in Notes, or switch to between.",
        "ja": "このマーカーは音の高さが分からないので、倍音だけは使えません。音符から音を選んでマーカーを作るか、倍音の間にしてください。",
        "zh-Hans": "这个标记不知道音高，不能只修泛音。请在音符里选音来做标记，或改成泛音之间。",
    },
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
    "완성본을 먼저 만들어 주세요.": {
        "en": "Make the finished song first.",
        "ja": "先に完成版を作ってください。",
        "zh-Hans": "请先生成成品。",
    },
    "코덱 미리듣기를 만들지 못했어요: {why}": {
        "en": "Could not make the codec preview: {why}",
        "ja": "コーデック試聴を作れませんでした: {why}",
        "zh-Hans": "没能生成编码试听：{why}",
    },
    "이 Mac에 인코더가 없음 ({names})": {
        "en": "no encoder on this Mac ({names})",
        "ja": "この Mac にエンコーダがない（{names}）",
        "zh-Hans": "这台 Mac 没有编码器（{names}）",
    },
    "소리가 짧게 돌아옴 ({names})": {
        "en": "came back short ({names})",
        "ja": "音が短く戻った（{names}）",
        "zh-Hans": "解码回来变短了（{names}）",
    },
    "시간을 맞출 수 없음 ({names})": {
        "en": "could not be lined up ({names})",
        "ja": "時間を合わせられない（{names}）",
        "zh-Hans": "无法对齐时间（{names}）",
    },
    "압축 실패 ({names})": {
        "en": "the encoder failed ({names})",
        "ja": "圧縮に失敗（{names}）",
        "zh-Hans": "压缩失败（{names}）",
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
