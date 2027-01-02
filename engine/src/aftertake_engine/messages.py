"""Error messages in the app's language.

The app runs engine commands with AFTERTAKE_LANG set to its language (ko, en, ja, zh-Hans); the AI and the CLI
get Korean. Only messages the app can show are here: the Korean text is the key, `{name}` fields are filled in.
What the engine writes into project files carries a key and arguments instead (checkup `msg`, stems `why_key`),
so the app can show it in any language later.
"""
from __future__ import annotations

import os

TABLE: dict[str, dict[str, str]] = {
    "마커가 바뀌어 이펙트 수정본을 적용하지 않았어요.": {
        "en": "The marker changed, so the effects fix was not applied.",
        "ja": "マーカーが変わったため、エフェクト修正は適用されませんでした。",
        "zh-Hans": "标记已更改，因此未应用效果修复。",
    },
    "녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요.": {
        "en": "The marker changed while recording. Check the range again.",
        "ja": "録音中にマーカーが変わりました。範囲を確認してください。",
        "zh-Hans": "录音期间标记有变化。请重新确认范围。",
    },
    "건너뛴 파일: {names}": {
        "en": "Skipped files: {names}",
        "ja": "スキップしたファイル: {names}",
        "zh-Hans": "已跳过的文件：{names}",
    },
    "이름을 알아볼 수 있는 스템이 없어요: {names}": {
        "en": "No recognizable stem names found: {names}",
        "ja": "ステムと判別できる名前がありません: {names}",
        "zh-Hans": "没有可识别的分轨名称：{names}",
    },
    "전체 믹스로 선택한 파일: {name}": {
        "en": "Selected as full mix: {name}",
        "ja": "フルミックスとして選んだファイル: {name}",
        "zh-Hans": "选为完整混音的文件：{name}",
    },
    "스템이나 MIDI만 있고 전체 믹스 오디오를 찾지 못했어요. 전체 곡을 audio.wav로 추가하거나 열린 곡에 스템을 넣고, MIDI는 비트 프로젝트로 가져오세요. 확인할 파일: {names}": {
        "en": "No clear full mix found. Include the full song as audio.wav or add stems to an open song. You can import MIDI into a beat project. Check these files: {names}",
        "ja": "フルミックスが見つかりません。曲全体を audio.wav として追加するか、開いている曲にステムを追加してください。MIDI はビートプロジェクトに取り込めます。対象ファイル: {names}",
        "zh-Hans": "找不到明确的完整混音。请将整首歌命名为 audio.wav 加入，或把分轨添加到已打开的歌曲中。MIDI 可导入节拍项目。请检查：{names}",
    },
    "SMPTE 시간 분할은 지원하지 않아요. PPQ 형식으로 저장해 주세요.": {
        "en": "SMPTE time division is not supported. Save the MIDI using PPQ.",
        "ja": "SMPTE 時間分割には対応していません。PPQ 形式で保存してください。",
        "zh-Hans": "不支持 SMPTE 时间划分。请以 PPQ 格式保存 MIDI。",
    },
    "MIDI에 가져올 음표가 없어요.": {
        "en": "There are no MIDI notes to import.",
        "ja": "取り込める MIDI 音符がありません。",
        "zh-Hans": "没有可导入的 MIDI 音符。",
    },
    "비트에 넣을 수 있는 한도를 넘었어요. 더 짧은 구간이나 적은 트랙을 선택하세요. ({limit})": {
        "en": "Beat limit exceeded. Choose a shorter range or fewer tracks. ({limit})",
        "ja": "ビートの上限を超えました。短い区間か少ないトラックを選んでください。({limit})",
        "zh-Hans": "超过节拍项目上限。请选择较短的片段或较少的音轨。({limit})",
    },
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
    "스템에서는 클릭 제거, 디에서, 쇳소리 제거, 동적 정리, 목소리 온기만 쓸 수 있어요. 다른 이펙트({names})는 끄거나 곡 전체에서 고쳐 주세요.": {
        "en": "On a stem only Declick, De-esser, De-shimmer, Dynamic cleanup and Vocal warmth work. Turn the other effects ({names}) off, or fix it on the whole song.",
        "ja": "ステムではデクリック、ディエッサー、金属音除去、動的整理、声の温かみだけ使えます。ほかのエフェクト（{names}）はオフにするか、曲全体で直してください。",
        "zh-Hans": "分轨上只能用去咔嗒声、去齿音、去金属声、动态整理和人声温暖感。请关掉其他效果（{names}），或在整首歌上修。",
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
    "스템에서는 클릭 제거, 디에서, 쇳소리 제거, 동적 정리, 목소리 온기만 쓸 수 있어요. 그중 하나를 켜 주세요.": {
        "en": "On a stem only Declick, De-esser, De-shimmer, Dynamic cleanup and Vocal warmth work. Turn one of them on.",
        "ja": "ステムではデクリック、ディエッサー、金属音除去、動的整理、声の温かみだけ使えます。どれかをオンにしてください。",
        "zh-Hans": "分轨上只能用去咔嗒声、去齿音、去金属声、动态整理和人声温暖感。请打开其中一个。",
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
    "이 컴퓨터에 인코더가 없음 ({names})": {
        "en": "no encoder on this computer ({names})",
        "ja": "このコンピュータにエンコーダがない（{names}）",
        "zh-Hans": "这台电脑没有编码器（{names}）",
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
    "내보낼 폴더가 없습니다: {path}": {
        "en": "No such export folder: {path}",
        "ja": "書き出し先のフォルダが見つかりません: {path}",
        "zh-Hans": "找不到导出文件夹：{path}",
    },
    "지원하지 않는 DAW 형식이에요: {format}": {
        "en": "Unsupported DAW format: {format}",
        "ja": "対応していない DAW 形式です: {format}",
        "zh-Hans": "不支持的 DAW 格式：{format}",
    },
    "export_daw를 쓰려면 export_dir도 함께 지정해 주세요.": {
        "en": "Specify export_dir together when using export_daw.",
        "ja": "export_daw を使うときは export_dir も指定してください。",
        "zh-Hans": "使用 export_daw 时，请一并指定 export_dir。",
    },
    "지원하지 않는 MCP 프로파일이에요: {profile} ({names} 중 하나)": {
        "en": "Unsupported MCP profile: {profile} (one of {names})",
        "ja": "対応していない MCP プロファイルです: {profile}（{names} のどれか）",
        "zh-Hans": "不支持的 MCP 配置档：{profile}（{names} 之一）",
    },
    "음정 이동(cents)은 -200~200 사이의 숫자여야 합니다: {value}": {
        "en": "Pitch shift (cents) must be a number between -200 and 200: {value}",
        "ja": "音程の移動（cents）は -200〜200 の数値にしてください: {value}",
        "zh-Hans": "音高偏移（cents）必须是 -200 到 200 之间的数字：{value}",
    },
    "박자 이동(shift_ms)은 -120~120 사이의 숫자여야 합니다: {value}": {
        "en": "Timing shift (shift_ms) must be a number between -120 and 120: {value}",
        "ja": "タイミングの移動（shift_ms）は -120〜120 の数値にしてください: {value}",
        "zh-Hans": "节奏偏移（shift_ms）必须是 -120 到 120 之间的数字：{value}",
    },
    "음이 짧아 박자를 그만큼 옮길 수 없어요. 박자 이동을 줄여 주세요.": {
        "en": "This note is too short to shift that far. Reduce the timing shift.",
        "ja": "音が短すぎてタイミングをそこまで動かせません。タイミングの移動量を減らしてください。",
        "zh-Hans": "这个音太短，没法移动这么多。请减小节奏偏移。",
    },
    "곡 처음에 너무 가까워 음의 시작을 옮길 수 없어요.": {
        "en": "Too close to the start of the song to shift this note's onset earlier.",
        "ja": "曲の先頭に近すぎるため、この音の入りを前に動かせません。",
        "zh-Hans": "离歌曲开头太近，没法把这个音的起始位置往前提。",
    },
    "음정/박자 교정은 배음만/배음 사이 고치기와 함께 쓸 수 없어요. 마커의 배음 설정을 끄거나 음정/박자 카드를 꺼 주세요.": {
        "en": "Pitch/timing correction cannot be used with partials-only or between-partials mode. Turn off harmonics on this marker or turn off Pitch & Timing.",
        "ja": "音程・タイミング補正は「倍音のみ／倍音の間」と一緒に使えません。マーカーの倍音設定をオフにするか、音程・タイミングカードをオフにしてください。",
        "zh-Hans": "音高/节奏修正不能与“仅泛音/泛音之间”模式同时使用。请关闭此标记的泛音设置，或关闭音高/节奏效果卡。",
    },
    "음정/박자 교정은 로컬로 나눈 스템(예: 보컬)에서만 쓸 수 있어요.": {
        "en": "Pitch/timing correction can only be used on locally separated stems (such as vocals).",
        "ja": "音程・タイミング補正はローカルで分離したステム（ボーカルなど）でだけ使えます。",
        "zh-Hans": "音高/节奏修正只能用于本地分离的分轨（例如人声）。",
    },
    "Suno 스템은 원곡과 위상이 달라 음정을 옮기면 목소리가 겹쳐 들려요. 로컬 스템 분리 후 사용해 주세요.": {
        "en": "Suno stems differ in phase from the song, so shifting pitch doubles the voice. Run local stem separation first.",
        "ja": "Suno ステムは原曲と位相が異なるため、音程を動かすと声が二重に聞こえます。ローカルでステム分離してから使ってください。",
        "zh-Hans": "Suno 分轨与原曲相位不同，移调会让声音听起来重影。请先运行本地分轨后再使用。",
    },
    "이 마커는 박자 지키기 설정이 켜져 있어요. 박자 이동(shift_ms)을 0으로 두거나 박자 지키기를 꺼 주세요.": {
        "en": "Keep timing is enabled on this marker. Set shift_ms to 0 or turn off Keep timing.",
        "ja": "このマーカーは「リズムを保つ」がオンです。shift_ms を 0 にするか、「リズムを保つ」をオフにしてください。",
        "zh-Hans": "此标记已开启“保持节奏”。请将 shift_ms 设为 0，或关闭保持节奏。",
    },
    "이 음 자리에는 {name} 스템 소리가 거의 없어 음정을 옮길 수 없어요.": {
        "en": "There is almost no {name} stem audio at this note, so its pitch cannot be shifted.",
        "ja": "この音の位置には {name} ステムの音がほとんどないため、音程を動かせません。",
        "zh-Hans": "这个音的位置几乎没有 {name} 分轨的声音，没法调整音高。",
    },
    "심볼릭 링크에는 가져올 수 없어요: {path}": {
        "en": "Cannot import into a symbolic link: {path}",
        "ja": "シンボリックリンクには取り込めません: {path}",
        "zh-Hans": "不能导入到符号链接路径：{path}",
    },
    "ZIP 파일을 읽지 못했어요: {path}": {
        "en": "Could not read ZIP file: {path}",
        "ja": "ZIP ファイルを読めませんでした: {path}",
        "zh-Hans": "无法读取 ZIP 文件：{path}",
    },
    "올바른 프로젝트 이름이 아니에요: {slug}": {
        "en": "Not a valid project name: {slug}",
        "ja": "正しいプロジェクト名ではありません: {slug}",
        "zh-Hans": "不是有效的项目名称：{slug}",
    },
    "ZIP에서 안전하지 않은 경로를 찾았어요: {path}": {
        "en": "Found an unsafe path inside the ZIP archive: {path}",
        "ja": "ZIP 内に安全でないパスが見つかりました: {path}",
        "zh-Hans": "在 ZIP 压缩包中发现不安全的路径：{path}",
    },
    "whisper 전사 파일을 읽지 못했어요: {error}": {
        "en": "Could not read Whisper transcript file: {error}",
        "ja": "Whisper の書き起こしファイルを読めませんでした: {error}",
        "zh-Hans": "无法读取 Whisper 转录文件：{error}",
    },
    "프로젝트 밖의 파일은 다룰 수 없어요: {path}": {
        "en": "Cannot access a path outside the project: {path}",
        "ja": "プロジェクト外のファイルは扱えません: {path}",
        "zh-Hans": "无法访问项目文件夹以外的路径：{path}",
    },
    "허용된 프로젝트 하위 폴더 안의 파일만 다룰 수 있어요: {path}": {
        "en": "Only files inside allowed project subfolders can be accessed: {path}",
        "ja": "許可されたプロジェクト内のサブフォルダのファイルだけ扱えます: {path}",
        "zh-Hans": "只能访问允许的项目子文件夹中的文件：{path}",
    },
    "심볼릭 링크는 다룰 수 없어요: {path}": {
        "en": "Cannot access a symbolic link: {path}",
        "ja": "シンボリックリンクは扱えません: {path}",
        "zh-Hans": "无法操作符号链接：{path}",
    },
    "알 수 없는 모델입니다: {id}": {
        "en": "Unknown model: {id}",
        "ja": "不明なモデルです: {id}",
        "zh-Hans": "未知的模型：{id}",
    },
    "안전한 HTTPS 모델 주소만 지원합니다: {url}": {
        "en": "Only HTTPS model URLs are supported: {url}",
        "ja": "安全な HTTPS のモデル URL のみ対応しています: {url}",
        "zh-Hans": "仅支持安全的 HTTPS 模型下载地址：{url}",
    },
    "{name} 모델({license})은 상업 사용 주의가 필요합니다. 주의 안내를 확인한 뒤 다시 실행해 주세요.": {
        "en": "The {name} model ({license}) requires caution for commercial release. Review the notice and run again with explicit confirmation.",
        "ja": "{name} モデル（{license}）は商用利用に注意が必要です。案内を確認したうえで再実行してください。",
        "zh-Hans": "{name} 模型（{license}）用于商业发行时需要注意授权限制。请确认提示后再重新运行。",
    },
    "모델 파일이 아직 내려받아져 있지 않습니다({id}, 약 {mb} MB). 먼저 모델을 받아 주세요.": {
        "en": "Model file is not downloaded yet ({id}, ~{mb} MB). Download it first.",
        "ja": "モデルファイルがまだダウンロードされていません（{id}、約 {mb} MB）。先にダウンロードしてください。",
        "zh-Hans": "模型文件尚未下载（{id}，约 {mb} MB）。请先下载模型。",
    },
    "내려받은 {name} 모델의 SHA-256 체크섬이 일치하지 않아요.": {
        "en": "The downloaded {name} model failed SHA-256 verification.",
        "ja": "ダウンロードした {name} モデルの SHA-256 チェックサムが一致しません。",
        "zh-Hans": "下载的 {name} 模型 SHA-256 校验和不匹配。",
    },
    "모델 부속 파일이 없습니다({id}/{file}). 모델을 다시 내려받아 주세요.": {
        "en": "Missing model sidecar file ({id}/{file}). Re-download the model.",
        "ja": "モデルの付属ファイルが見つかりません（{id}/{file}）。モデルを再ダウンロードしてください。",
        "zh-Hans": "缺少模型附属文件（{id}/{file}）。请重新下载该模型。",
    },
    "{name} 모델을 내려받지 못했어요: {err}": {
        "en": "Could not download the {name} model: {err}",
        "ja": "{name} モデルをダウンロードできませんでした: {err}",
        "zh-Hans": "未能下载 {name} 模型：{err}",
    },
    "모델 부속 파일 체크섬이 맞지 않습니다({id}/{file}).": {
        "en": "Model sidecar checksum mismatch ({id}/{file}).",
        "ja": "モデルの付属ファイルのチェックサムが一致しません（{id}/{file}）。",
        "zh-Hans": "模型附属文件校验和不匹配（{id}/{file}）。",
    },
    "모델 파일 체크섬이 맞지 않습니다({id}). 캐시를 지운 뒤 다시 받아 주세요.": {
        "en": "Model checksum mismatch ({id}). Clear the cache and re-download.",
        "ja": "モデルのチェックサムが一致しません（{id}）。キャッシュを消してから再ダウンロードしてください。",
        "zh-Hans": "模型文件校验和不匹配（{id}）。请清除缓存后重新下载。",
    },
    "선택 의존성({extra})이 설치되어 있지 않아 {name} 모델을 내려받을 수 없어요.": {
        "en": "Optional dependency ({extra}) is not installed, so {name} cannot be downloaded.",
        "ja": "オプション依存（{extra}）が入っていないため、{name} モデルをダウンロードできません。",
        "zh-Hans": "未安装可选依赖（{extra}），无法下载 {name} 模型。",
    },
    "스템을 만드는 동안 원곡 파일이 바뀌었어요. 다시 실행해 주세요.": {
        "en": "The original song file changed while separating stems. Please run again.",
        "ja": "ステム処理中に原曲ファイルが変わりました。やり直してください。",
        "zh-Hans": "处理分轨期间原曲文件发生了变化，请重试。",
    },
    "로컬 스템 분리(MLX)를 쓰려면 [ml-mlx] 선택 패키지가 필요합니다: uv sync --extra ml-mlx": {
        "en": "Local stem separation (MLX) requires the [ml-mlx] optional extra: uv sync --extra ml-mlx",
        "ja": "ローカルのステム分離（MLX）には [ml-mlx] オプションが必要です: uv sync --extra ml-mlx",
        "zh-Hans": "本地分轨（MLX）需要安装 [ml-mlx] 可选依赖包：uv sync --extra ml-mlx",
    },
    "로컬 스템 분리(ONNX)를 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: uv sync --extra ml-onnx (Windows GPU: uv sync --extra ml-win)": {
        "en": "Local stem separation (ONNX) requires the [ml-onnx] optional extra: uv sync --extra ml-onnx (Windows GPU: uv sync --extra ml-win)",
        "ja": "ローカルのステム分離（ONNX）には [ml-onnx] オプションが必要です: uv sync --extra ml-onnx（Windows の GPU: uv sync --extra ml-win）",
        "zh-Hans": "本地分轨（ONNX）需要安装 [ml-onnx] 可选依赖包：uv sync --extra ml-onnx（Windows GPU：uv sync --extra ml-win）",
    },
    "이 컴퓨터의 로컬 스템 분리(ONNX)는 6stems를 지원하지 않아요. 6stems는 Apple Silicon Mac의 MLX에서만 쓸 수 있어요.": {
        "en": "Local stem separation on this computer (ONNX) does not support 6stems. 6stems needs MLX on a Mac with Apple silicon.",
        "ja": "このコンピューターのローカルステム分離（ONNX）は 6stems に対応していません。6stems は Apple シリコン搭載 Mac の MLX でのみ使えます。",
        "zh-Hans": "此电脑上的本地分轨（ONNX）不支持 6stems。6stems 只能在 Apple 芯片 Mac 上通过 MLX 使用。",
    },
    "AFTERTAKE_STEM_BACKEND는 mlx 또는 onnx여야 해요: {value}": {
        "en": "AFTERTAKE_STEM_BACKEND must be mlx or onnx: {value}",
        "ja": "AFTERTAKE_STEM_BACKEND は mlx または onnx にしてください: {value}",
        "zh-Hans": "AFTERTAKE_STEM_BACKEND 必须是 mlx 或 onnx：{value}",
    },
    "AFTERTAKE_4STEM_BACKEND는 htdemucs, hybrid, scnet 또는 subroformer여야 해요: {value}": {
        "en": "AFTERTAKE_4STEM_BACKEND must be htdemucs, hybrid, scnet, or subroformer: {value}",
        "ja": "AFTERTAKE_4STEM_BACKEND は htdemucs・hybrid・scnet・subroformer のいずれかにしてください: {value}",
        "zh-Hans": "AFTERTAKE_4STEM_BACKEND 必须是 htdemucs、hybrid、scnet 或 subroformer：{value}",
    },
    "4스템 모델은 subroformer, scnet, hybrid 또는 htdemucs여야 해요: {value}": {
        "en": "4-stem model must be subroformer, scnet, hybrid, or htdemucs: {value}",
        "ja": "4ステムのモデルは subroformer・scnet・hybrid・htdemucs のいずれかにしてください: {value}",
        "zh-Hans": "4 分轨模型必须是 subroformer、scnet、hybrid 或 htdemucs：{value}",
    },
    "--model 옵션은 4stems 모드에서만 지정할 수 있어요: {value}": {
        "en": "The --model option can only be used with 4stems mode: {value}",
        "ja": "--model オプションは 4stems モードでのみ指定できます: {value}",
        "zh-Hans": "--model 选项只能在 4stems 模式下使用：{value}",
    },
    "HTDemucs 모델은 Apple Silicon Mac의 MLX에서만 쓸 수 있어요. ONNX에서는 subroformer, scnet 또는 hybrid를 사용해 주세요.": {
        "en": "HTDemucs is only available with MLX on Apple silicon Mac. Use subroformer, scnet, or hybrid on ONNX Runtime.",
        "ja": "HTDemucs は Apple シリコン搭載 Mac の MLX でのみ利用できます。ONNX Runtime では subroformer・scnet・hybrid をお使いください。",
        "zh-Hans": "HTDemucs 仅可在 Apple 芯片 Mac 上通过 MLX 使用。ONNX Runtime 请改用 subroformer、scnet 或 hybrid。",
    },
    "4스템 분리 중…": {
        "en": "Separating 4 stems…",
        "ja": "4ステムを分離中…",
        "zh-Hans": "正在分离 4 分轨…",
    },
    "SubRoformer 가중치 파일 헤더를 읽을 수 없어요: {path}": {
        "en": "Could not read SubRoformer safetensors header: {path}",
        "ja": "SubRoformer の重みファイルヘッダーを読み取れません: {path}",
        "zh-Hans": "无法读取 SubRoformer 权重文件头：{path}",
    },
    "SubRoformer 가중치 파일이 손상되었어요: {path}": {
        "en": "SubRoformer weights file appears truncated or corrupt: {path}",
        "ja": "SubRoformer の重みファイルが破損しています: {path}",
        "zh-Hans": "SubRoformer 权重文件已损坏或不完整：{path}",
    },
    "지원하지 않는 safetensors 텐서 형식입니다: {dtype}": {
        "en": "Unsupported safetensors tensor dtype: {dtype}",
        "ja": "未対応の safetensors テンソル形式です: {dtype}",
        "zh-Hans": "不支持的 safetensors 张量数据类型：{dtype}",
    },
    "SubRoformer DSP 버퍼가 파일에 없어요: {keys}": {
        "en": "SubRoformer checkpoint is missing DSP filter buffers: {keys}",
        "ja": "SubRoformer チェックポイントに DSP フィルターが見つかりません: {keys}",
        "zh-Hans": "SubRoformer 检查点缺少 DSP 滤波器缓冲区：{keys}",
    },
    "SubRoformer 가중치 텐서가 누락되었어요: {key}": {
        "en": "SubRoformer checkpoint is missing weight tensor: {key}",
        "ja": "SubRoformer チェックポイントに重みテンソルが見つかりません: {key}",
        "zh-Hans": "SubRoformer 检查点缺少权重张量：{key}",
    },
    "ONNX 스템 분리 모델의 입출력이 설정과 맞지 않아요: {detail}": {
        "en": "The ONNX stem separation model's inputs and outputs do not match its config: {detail}",
        "ja": "ONNX ステム分離モデルの入出力が設定と一致しません: {detail}",
        "zh-Hans": "ONNX 分轨模型的输入输出与配置不符：{detail}",
    },
    "드럼·베이스 분리 중… {pct}% ({done}/{total})": {
        "en": "Separating drums and bass… {pct}% ({done}/{total})",
        "ja": "ドラムとベースを分離中… {pct}% ({done}/{total})",
        "zh-Hans": "正在分离鼓和贝斯… {pct}% ({done}/{total})",
    },
    "Kim MelBand RoFormer 모델 설정 파일(config.json)이 필요해요.": {
        "en": "Kim MelBand RoFormer requires config.json alongside its weights.",
        "ja": "Kim MelBand RoFormer には設定ファイル（config.json）が必要です。",
        "zh-Hans": "Kim MelBand RoFormer 需要同目录下的配置文件 config.json。",
    },
    "Kim MelBand RoFormer의 가중치가 모델 설정과 맞지 않아요.": {
        "en": "Kim MelBand RoFormer weights do not match config.json.",
        "ja": "Kim MelBand RoFormer の重みがモデル設定と一致しません。",
        "zh-Hans": "Kim MelBand RoFormer 的权重与模型配置不匹配。",
    },
    "Demucs 모델 파일 이름이 맞지 않아요: {name}": {
        "en": "Unexpected Demucs model filename: {name}",
        "ja": "Demucs モデルファイル名が一致しません: {name}",
        "zh-Hans": "Demucs 模型文件名不匹配：{name}",
    },
    "로컬 스템에 NaN 또는 Inf 샘플이 있어요.": {
        "en": "Local stem output contains NaN or Inf samples.",
        "ja": "ローカルステムに NaN または Inf のサンプルが含まれています。",
        "zh-Hans": "本地分轨输出包含 NaN 或 Inf 采样点。",
    },
    "로컬 스템의 채널 형식이 올바르지 않아요.": {
        "en": "Local stem output has an invalid channel layout.",
        "ja": "ローカルステムのチャンネル形式が正しくありません。",
        "zh-Hans": "本地分轨的声道格式不正确。",
    },
    "로컬 스템의 채널 수가 원곡과 달라요.": {
        "en": "Local stem channel count does not match the song.",
        "ja": "ローカルステムのチャンネル数が原曲と異なります。",
        "zh-Hans": "本地分轨的声道数与原曲不一致。",
    },
    "로컬 스템 모드는 vocals, 4stems, 6stems 중 하나여야 해요.": {
        "en": "Local stem mode must be one of vocals, 4stems, or 6stems.",
        "ja": "ローカルステムのモードは vocals・4stems・6stems のいずれかにしてください。",
        "zh-Hans": "本地分轨模式必须是 vocals、4stems 或 6stems 之一。",
    },
    "분리할 수 있는 원곡 샘플이 없어요.": {
        "en": "No valid song audio samples to separate.",
        "ja": "分離できる原曲のオーディオがありません。",
        "zh-Hans": "没有可用于分轨的原曲音频。",
    },
    "로컬 모델이 이 모드에 필요한 스템을 반환하지 않았어요.": {
        "en": "The local model did not return the required stems for this mode.",
        "ja": "ローカルモデルがこのモードに必要なステムを返しませんでした。",
        "zh-Hans": "本地模型未返回此模式所需的分轨。",
    },
    "로컬 스템을 합한 결과가 원곡과 일치하지 않아요.": {
        "en": "The summed local stems do not reconstruct the original song.",
        "ja": "ローカルステムの合計が原曲と一致しません。",
        "zh-Hans": "本地分轨叠加结果与原曲不一致。",
    },
    "로컬 스템 분리에 실패했어요: {error}": {
        "en": "Local stem separation failed: {error}",
        "ja": "ローカルステム分離に失敗しました: {error}",
        "zh-Hans": "本地分轨失败：{error}",
    },
    "스템 분리를 취소했어요.": {
        "en": "Stem separation was cancelled.",
        "ja": "ステム分離をキャンセルしました。",
        "zh-Hans": "已取消分轨。",
    },
    "보컬 분리 중… {pct}% ({done}/{total})": {
        "en": "Separating vocals… {pct}% ({done}/{total})",
        "ja": "ボーカルを分離中… {pct}% ({done}/{total})",
        "zh-Hans": "正在分离人声… {pct}%（{done}/{total}）",
    },
    "스템 분리 중… ({done}/{total})": {
        "en": "Separating stems… ({done}/{total})",
        "ja": "ステムを分離中… ({done}/{total})",
        "zh-Hans": "正在分轨… （{done}/{total}）",
    },
    "6스템 분리 중…": {
        "en": "Separating 6 stems…",
        "ja": "6ステムを分離中…",
        "zh-Hans": "正在分离 6 分轨…",
    },
    "12스템 모델 불러오는 중…": {
        "en": "Loading 12-stem model…",
        "ja": "12ステムモデルを読み込み中…",
        "zh-Hans": "正在加载 12 分轨模型…",
    },
    "12스템 분리 중…": {
        "en": "Separating 12 stems…",
        "ja": "12ステムを分離中…",
        "zh-Hans": "正在分离 12 分轨…",
    },
    "12스템 파일 저장 중…": {
        "en": "Saving 12-stem audio files…",
        "ja": "12ステムの音声を保存中…",
        "zh-Hans": "正在保存 12 分轨音频文件…",
    },
    "분리 진행 중… {pct}% ({detail})": {
        "en": "Separating… {pct}% ({detail})",
        "ja": "分離中… {pct}% ({detail})",
        "zh-Hans": "正在分离… {pct}%（{detail}）",
    },
    "분리 진행 중… {pct}%": {
        "en": "Separating… {pct}%",
        "ja": "分離中… {pct}%",
        "zh-Hans": "正在分离… {pct}%",
    },
    "모델 확인 중: {name} (최초 실행 시 약 {size} MB)": {
        "en": "Checking model: {name} (about {size} MB on first run)",
        "ja": "モデルを確認中: {name}（初回は約 {size} MB）",
        "zh-Hans": "正在检查模型：{name}（首次运行约 {size} MB）",
    },
    "이 컴퓨터에서 오디오 분리 중…": {
        "en": "Separating audio on this computer…",
        "ja": "このコンピュータで音声を分離中…",
        "zh-Hans": "正在此电脑上分离音频…",
    },
    "스템 저장 및 음표 분석 중…": {
        "en": "Saving stems and analyzing notes…",
        "ja": "ステムの保存と音符の解析中…",
        "zh-Hans": "正在保存分轨并分析音符…",
    },
    "로컬 스템 {count}개, 합친 것과 원본의 차이 {db}dB": {
        "en": "Saved {count} local stems (sum vs. original: {db} dB)",
        "ja": "ローカルステム {count} 個（合算と原音の差 {db}dB）",
        "zh-Hans": "已生成 {count} 个本地分轨（合算与原曲误差 {db}dB）",
    },
    "커스텀 스템 러너 실행: {name} ({id})": {
        "en": "Running external stem runner: {name} ({id})",
        "ja": "外部ステムランナーを実行中: {name} ({id})",
        "zh-Hans": "正在运行外部分轨工具：{name} ({id})",
    },
    "스템 분리 품질은 fast(빠르게) 또는 precise(정밀하게) 중 하나여야 해요.": {
        "en": "Stem separation quality must be fast or precise.",
        "ja": "ステム分離の品質は fast（速く）か precise（精密に）のどちらかです。",
        "zh-Hans": "分轨质量必须是 fast（快速）或 precise（精细）。",
    },
    "이전 스템 {count}개를 stems/.backup에 보관했어요. 되돌릴 수 있어요.": {
        "en": "Kept the previous {count} stems in stems/.backup. You can restore them.",
        "ja": "以前のステム {count} 個を stems/.backup に保管しました。元に戻せます。",
        "zh-Hans": "已将之前的 {count} 条分轨保存在 stems/.backup，可以恢复。",
    },
    "되돌릴 이전 스템이 없어요.": {
        "en": "There are no previous stems to restore.",
        "ja": "元に戻せる以前のステムがありません。",
        "zh-Hans": "没有可恢复的之前分轨。",
    },
    "이전 스템 백업을 읽을 수 없어요: {error}": {
        "en": "Couldn't read the previous stems' backup: {error}",
        "ja": "以前のステムのバックアップを読み込めません: {error}",
        "zh-Hans": "无法读取之前分轨的备份：{error}",
    },
    "이전 스템은 지금과 다른 원곡에서 만든 것이라 되돌릴 수 없어요.": {
        "en": "The previous stems were made from different song audio, so they can't be restored.",
        "ja": "以前のステムは今とは別の原曲から作られたため、元に戻せません。",
        "zh-Hans": "之前的分轨来自不同的原曲音频，无法恢复。",
    },
    "이전 스템 백업에 파일이 없어요: {name}": {
        "en": "A file is missing from the previous stems' backup: {name}",
        "ja": "以前のステムのバックアップにファイルがありません: {name}",
        "zh-Hans": "之前分轨的备份中缺少文件：{name}",
    },
    "되돌릴 스템과 같은 이름의 파일이 이미 있어요: {name}": {
        "en": "A file with the same name as a stem to restore already exists: {name}",
        "ja": "元に戻すステムと同じ名前のファイルがすでにあります: {name}",
        "zh-Hans": "已存在与要恢复的分轨同名的文件：{name}",
    },
    "이전 스템 {count}개를 되돌렸어요.": {
        "en": "Restored the previous {count} stems.",
        "ja": "以前のステム {count} 個を元に戻しました。",
        "zh-Hans": "已恢复之前的 {count} 条分轨。",
    },
    "박자 분석 중 원곡 파일이 바뀌었어요. 다시 분석해 주세요.": {
        "en": "The original audio changed during beat analysis. Please run again.",
        "ja": "拍子・テンポ解析中に原曲ファイルが変わりました。やり直してください。",
        "zh-Hans": "节拍分析期间原曲文件发生了变化，请重新分析。",
    },
    "보컬이 시작 후 0.2초 이내에 들어와요.": {
        "en": "Vocals enter within 0.2 seconds of the start.",
        "ja": "ボーカルが曲の開始から 0.2 秒以内に入っています。",
        "zh-Hans": "人声在开始后 0.2 秒内就进入了。",
    },
    "Beat This! 모델로 박자를 분석하지 못했어요: {error}": {
        "en": "Could not analyze beats with Beat This!: {error}",
        "ja": "Beat This! モデルで拍子を解析できませんでした: {error}",
        "zh-Hans": "无法使用 Beat This! 模型分析节拍：{error}",
    },
    "시맨틱 검색을 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: uv sync --extra ml-onnx": {
        "en": "Semantic search requires the [ml-onnx] optional extra: uv sync --extra ml-onnx",
        "ja": "セマンティック検索には [ml-onnx] オプションが必要です: uv sync --extra ml-onnx",
        "zh-Hans": "语义搜索需要安装 [ml-onnx] 可选依赖包：uv sync --extra ml-onnx",
    },
    "원곡에 NaN 또는 Inf 샘플이 있어요.": {
        "en": "The song audio contains NaN or Inf samples.",
        "ja": "原曲オーディオに NaN または Inf のサンプルが含まれています。",
        "zh-Hans": "原曲音频包含 NaN 或 Inf 采样点。",
    },
    "시맨틱 검색어를 입력해 주세요.": {
        "en": "Enter a semantic search query.",
        "ja": "検索する音の説明を入力してください。",
        "zh-Hans": "请输入要搜索的声音描述。",
    },
    "검색 결과 수는 1 이상이어야 해요.": {
        "en": "Result limit must be at least 1.",
        "ja": "検索件数は 1 以上にしてください。",
        "zh-Hans": "搜索结果数量至少为 1。",
    },
    "시맨틱 검색 중 원곡 파일이 바뀌었어요. 다시 검색해 주세요.": {
        "en": "The original audio changed during semantic search. Please search again.",
        "ja": "検索中に原曲ファイルが変わりました。もう一度検索してください。",
        "zh-Hans": "搜索期间原曲文件发生了变化，请重新搜索。",
    },
    "CLAP 모델에 RoBERTa 토크나이저(tokenizer.json)가 필요해요.": {
        "en": "The CLAP model requires RoBERTa tokenizer.json alongside its weights.",
        "ja": "CLAP モデルには RoBERTa トークナイザー（tokenizer.json）が必要です。",
        "zh-Hans": "CLAP 模型需要同目录下的 RoBERTa 分词器文件 tokenizer.json。",
    },
    "CLAP의 오디오 임베딩 형식이 올바르지 않아요.": {
        "en": "Invalid CLAP audio embedding shape.",
        "ja": "CLAP の音声埋め込み形式が正しくありません。",
        "zh-Hans": "CLAP 音频向量格式不正确。",
    },
    "CLAP의 텍스트 임베딩 형식이 올바르지 않아요.": {
        "en": "Invalid CLAP text embedding shape.",
        "ja": "CLAP のテキスト埋め込み形式が正しくありません。",
        "zh-Hans": "CLAP 文本向量格式不正确。",
    },
    "CLAP 모델로 소리를 검색하지 못했어요: {error}": {
        "en": "Could not search audio with CLAP: {error}",
        "ja": "CLAP モデルで音を検索できませんでした: {error}",
        "zh-Hans": "无法使用 CLAP 模型搜索声音：{error}",
    },
    "검색 모드는 auto, standout, tone, semantic 중 하나여야 해요.": {
        "en": "Search mode must be one of auto, standout, tone, or semantic.",
        "ja": "検索モードは auto・standout・tone・semantic のいずれかにしてください。",
        "zh-Hans": "搜索模式必须是 auto、standout、tone 或 semantic 之一。",
    },
    "이 마커에서 고정음을 찾지 못했어요.": {
        "en": "No steady tone found in this marker.",
        "ja": "このマーカーでは持続音が見つかりませんでした。",
        "zh-Hans": "在此标记中未找到持续固定音。",
    },
    "시맨틱 검색에 쓸 소리 설명을 마커 메모에 적어 주세요.": {
        "en": "Write a sound description in the marker note for semantic search.",
        "ja": "セマンティック検索に使う音の説明をマーカーのメモに書いてください。",
        "zh-Hans": "请在标记备注中填写用于语义搜索的声音描述。",
    },
    "MIDI 파일 경로가 비어 있어요.": {
        "en": "The MIDI file path is empty.",
        "ja": "MIDI ファイルのパスが空です。",
        "zh-Hans": "MIDI 文件路径为空。",
    },
    "MIDI 파일 경로는 .mid 확장자여야 해요: {path}": {
        "en": "MIDI output path must end with .mid: {path}",
        "ja": "MIDI ファイルのパスは .mid 拡張子にしてください: {path}",
        "zh-Hans": "MIDI 文件路径必须以 .mid 结尾：{path}",
    },
    "MIDI 파일로 쓸 수 없는 경로예요: {path}": {
        "en": "Cannot write a MIDI file to this path: {path}",
        "ja": "このパスには MIDI ファイルを書き込めません: {path}",
        "zh-Hans": "无法将 MIDI 文件写入该路径：{path}",
    },
    "심볼릭 링크에는 저장할 수 없어요: {path}": {
        "en": "Cannot save to a symbolic link: {path}",
        "ja": "シンボリックリンクには保存できません: {path}",
        "zh-Hans": "无法保存到符号链接路径：{path}",
    },
    "{name} 모델({license})은 앱의 스템/가중치 라이선스 안내 또는 CLI(aftertake-engine models --download {id} --accept-non-commercial-notice)에서 사용자가 먼저 동의해야 MCP에서 실행할 수 있어요.": {
        "en": "The {name} weights ({license}) require prior user consent in the app's stem/weights notice or CLI (`aftertake-engine models --download {id} --accept-non-commercial-notice`) before running via MCP.",
        "ja": "{name}（{license}）を MCP から実行するには、先にアプリのステム／ウェイト案内または CLI（aftertake-engine models --download {id} --accept-non-commercial-notice）で同意が必要です。",
        "zh-Hans": "通过 MCP 运行 {name}（{license}）前，需先在应用的分轨／权重提示或 CLI（aftertake-engine models --download {id} --accept-non-commercial-notice）中由用户确认同意。",
    },
    "ZIP 안의 파일이 너무 많아요(최대 {n}개): {path}": {
        "en": "Too many entries in ZIP archive (max {n}): {path}",
        "ja": "ZIP アーカイブ内のファイル数が多すぎます（最大 {n} 個）: {path}",
        "zh-Hans": "ZIP 压缩包内的文件过多（最多 {n} 个）：{path}",
    },
    "ZIP 안에 대소문자만 다른 중복 경로가 있어요: {path}": {
        "en": "ZIP archive contains paths that collide on case-insensitive filesystems: {path}",
        "ja": "ZIP アーカイブ内に大文字・小文字のみ異なる重複パスがあります: {path}",
        "zh-Hans": "ZIP 压缩包中存在仅大小写不同的冲突路径：{path}",
    },
    "ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}": {
        "en": "ZIP archive expands past the 4 GiB limit: {path}",
        "ja": "ZIP の展開サイズが大きすぎます（上限 4 GiB）: {path}",
        "zh-Hans": "ZIP 解压总大小超过 4 GiB 上限：{path}",
    },
    "ZIP 압축률이 너무 높아 풀 수 없어요: {path}": {
        "en": "Refusing ZIP entry with suspicious compression ratio: {path}",
        "ja": "ZIP の圧縮率が高すぎるため展開できません: {path}",
        "zh-Hans": "ZIP 条目压缩率异常过高，无法解压：{path}",
    },
    "원곡 오디오가 바뀌어 이전 스템으로 수정할 수 없어요. 스템을 다시 나누거나 가져와 주세요.": {
        "en": "The original song audio changed, so earlier stems can no longer be used for fixes. Separate or import stems again.",
        "ja": "原曲オーディオが変更されたため、以前のステムでは修正できません。もう一度ステムを分離または取り込んでください。",
        "zh-Hans": "原曲音频已更改，无法继续使用旧分轨进行修复。请重新分离或导入分轨。",
    },
    "선택한 음이 곡 범위를 벗어나 음정을 옮길 수 없어요.": {
        "en": "The selected note falls outside the song bounds, so pitch cannot be shifted.",
        "ja": "選択した音が曲の範囲外にあるため、音程を動かせません。",
        "zh-Hans": "所选音符超出歌曲范围，无法调整音高。",
    },
    "{name}: MIDI 파일을 읽지 못했습니다 ({error})": {
        "en": "{name}: could not read MIDI file ({error})",
        "ja": "{name}: MIDI ファイルを読めませんでした（{error}）",
        "zh-Hans": "{name}：无法读取 MIDI 文件（{error}）",
    },
    "MIDI 파일이 없습니다: {path}": {
        "en": "No MIDI files found: {path}",
        "ja": "MIDI ファイルが見つかりません: {path}",
        "zh-Hans": "未找到 MIDI 文件：{path}",
    },
    "폴더 밖이나 심볼릭 링크 MIDI 파일은 가져올 수 없어요: {name}": {
        "en": "Cannot import symlink or out-of-folder MIDI file: {name}",
        "ja": "フォルダ外やシンボリックリンクの MIDI ファイルは取り込めません: {name}",
        "zh-Hans": "无法导入符号链接或文件夹外的 MIDI 文件：{name}",
    },
    "파일 이름에서 악기를 알 수 없습니다: {name} (vocals.mid, keyboard.mid …)": {
        "en": "Cannot determine instrument part from filename: {name} (vocals.mid, keyboard.mid …)",
        "ja": "ファイル名から楽器を判別できません: {name}（vocals.mid, keyboard.mid など）",
        "zh-Hans": "无法从文件名识别乐器声部：{name}（如 vocals.mid、keyboard.mid 等）",
    },
    "{name}: 이 프로젝트의 악기별 소리에 {part}가 없습니다": {
        "en": "{name}: this project's stems do not include {part}",
        "ja": "{name}: このプロジェクトのステムに {part} がありません",
        "zh-Hans": "{name}：此项目的分轨中不包含 {part}",
    },
    "지원하지 않는 오디오 형식이에요: {format}": {
        "en": "Unsupported audio format: {format}",
        "ja": "未対応のオーディオ形式です: {format}",
        "zh-Hans": "不支持的音频格式：{format}",
    },
    "파일이나 폴더를 찾지 못했어요: {path}": {
        "en": "File or folder not found: {path}",
        "ja": "ファイルまたはフォルダが見つかりません: {path}",
        "zh-Hans": "未找到文件或文件夹：{path}",
    },
    "지원하지 않는 파일 형식이에요: {path}": {
        "en": "Unsupported file type: {path}",
        "ja": "対応していないファイル形式です: {path}",
        "zh-Hans": "不支持的文件类型：{path}",
    },
    "가져온 스템이 원곡과 샘플 단위로 일치하지 않아 리테이크/음정 수정에 쓸 수 없어요.": {
        "en": "Imported stems do not match the original song sample-for-sample and cannot be used for vocal retake or pitch edits.",
        "ja": "取り込んだステムが原曲とサンプル単位で一致しないため、リテイクや音程修正に使えません。",
        "zh-Hans": "导入的分轨与原曲未按采样精确对齐，无法用于重录或音高修正。",
    },
    "녹음에 쓴 스템 세대가 바뀌었어요. 스템을 다시 확인해 주세요.": {
        "en": "The stem generation used for this recording has changed. Please check your stems again.",
        "ja": "録音に使ったステムの世代が変わりました。ステムをもう一度確認してください。",
        "zh-Hans": "用于此录音的分轨代次已变更。请重新检查分轨。",
    },
    "프로젝트 폴더 밖의 경로는 MCP에서 열 수 없어요: {path}": {
        "en": "Paths outside the projects folder cannot be opened over MCP: {path}",
        "ja": "プロジェクトフォルダ外のパスは MCP から開けません: {path}",
        "zh-Hans": "无法通过 MCP 打开项目文件夹之外的路径：{path}",
    },
    "허용된 내보내기 폴더 밖에는 저장할 수 없어요: {path}": {
        "en": "Exports cannot be written outside the allowed export folders: {path}",
        "ja": "許可された書き出し先フォルダの外には保存できません: {path}",
        "zh-Hans": "不能保存到允许的导出文件夹之外：{path}",
    },
    "모델 체크섬(SHA-256)이 지정되지 않았어요: {name}": {
        "en": "Model SHA-256 checksum is not specified: {name}",
        "ja": "モデルの SHA-256 チェックサムが指定されていません: {name}",
        "zh-Hans": "未指定模型的 SHA-256 校验和：{name}",
    },
    "모델 리비전이 지정되지 않았어요: {id}": {
        "en": "Model revision is not specified: {id}",
        "ja": "モデルのリビジョンが指定されていません: {id}",
        "zh-Hans": "未指定模型修订版本：{id}",
    },
    "러너 설정 형식이 올바르지 않아요.": {
        "en": "The custom stem runner configuration format is invalid.",
        "ja": "カスタムステムランナーの設定形式が正しくありません。",
        "zh-Hans": "自定义分轨运行器配置格式无效。",
    },
    "러너 이름은 1~80자의 비어 있지 않은 문자열이어야 해요.": {
        "en": "Runner name must be a non-empty string between 1 and 80 characters.",
        "ja": "ランナー名は 1〜80 文字の空でない文字列である必要があります。",
        "zh-Hans": "运行器名称必须为 1 至 80 个字符的非空字符串。",
    },
    "러너 ID가 올바르지 않아요 (영문 소문자, 숫자, ., _, -): {id}": {
        "en": "Invalid runner ID (use lowercase letters, digits, ., _, -): {id}",
        "ja": "ランナー ID が正しくありません（英小文字・数字・.・_・- のみ）: {id}",
        "zh-Hans": "运行器 ID 无效（仅限小写字母、数字、.、_、-）：{id}",
    },
    "실행 파일 경로 또는 명령을 입력해 주세요.": {
        "en": "Please enter an executable path or command.",
        "ja": "実行ファイルのパスまたはコマンドを入力してください。",
        "zh-Hans": "请输入可执行文件路径或命令。",
    },
    "실행 인자 목록이 비어 있어요. {{input}}과 {{output_dir}}이 필요해요.": {
        "en": "Arguments cannot be empty. Both {{input}} and {{output_dir}} are required.",
        "ja": "実行引数が空です。{{input}} と {{output_dir}} の両方が必要です。",
        "zh-Hans": "参数列表不能为空，必须包含 {{input}} 和 {{output_dir}}。",
    },
    "실행 인자에 올바르지 않은 값이 있어요.": {
        "en": "Runner arguments contain an invalid value.",
        "ja": "実行引数に無効な値が含まれています。",
        "zh-Hans": "运行器参数包含无效值。",
    },
    "실행 인자에는 {{input}}과 {{output_dir}} 자리표시자가 모두 포함되어야 해요.": {
        "en": "Runner arguments must include both {{input}} and {{output_dir}} placeholders.",
        "ja": "実行引数には {{input}} と {{output_dir}} の両方のプレースホルダーが必要です。",
        "zh-Hans": "运行器参数必须同时包含 {{input}} 和 {{output_dir}} 占位符。",
    },
    "sample_locked는 auto, require 또는 off여야 해요: {value}": {
        "en": "sample_locked must be auto, require, or off: {value}",
        "ja": "sample_locked は auto・require・off のいずれかである必要があります: {value}",
        "zh-Hans": "sample_locked 必须为 auto、require 或 off：{value}",
    },
    "이용 약관 URL은 http:// 또는 https://로 시작해야 해요: {url}": {
        "en": "Terms URL must start with http:// or https://: {url}",
        "ja": "利用規約の URL は http:// または https:// で始まる必要があります: {url}",
        "zh-Hans": "条款 URL 必须以 http:// 或 https:// 开头：{url}",
    },
    "제한 시간은 {lo}~{hi}초 사이의 정수여야 해요.": {
        "en": "Timeout must be an integer between {lo} and {hi} seconds.",
        "ja": "タイムアウトは {lo}〜{hi} 秒の整数である必要があります。",
        "zh-Hans": "超时时间必须为 {lo} 至 {hi} 秒之间的整数。",
    },
    "커스텀 스템 러너 설정을 읽지 못했어요: {error}": {
        "en": "Couldn't read custom stem runner settings: {error}",
        "ja": "カスタムステムランナー設定を読み込めませんでした: {error}",
        "zh-Hans": "无法读取自定义分轨运行器配置：{error}",
    },
    "커스텀 스템 러너 설정 형식이 올바르지 않아요.": {
        "en": "Custom stem runner configuration file format is invalid.",
        "ja": "カスタムステムランナー設定ファイルの形式が正しくありません。",
        "zh-Hans": "自定义分轨运行器配置文件格式无效。",
    },
    "중복된 러너 ID가 있어요: {id}": {
        "en": "Duplicate custom stem runner ID: {id}",
        "ja": "重複したランナー ID があります: {id}",
        "zh-Hans": "存在重复的运行器 ID：{id}",
    },
    "실행할 커스텀 스템 러너를 지정해 주세요.": {
        "en": "Please specify a custom stem runner to run.",
        "ja": "実行するカスタムステムランナーを指定してください。",
        "zh-Hans": "请指定要运行的自定义分轨运行器。",
    },
    "등록된 커스텀 스템 러너를 찾지 못했어요: {id}": {
        "en": "Registered custom stem runner not found: {id}",
        "ja": "登録されたカスタムステムランナーが見つかりません: {id}",
        "zh-Hans": "未找到已注册的自定义分轨运行器：{id}",
    },
    "외부 분리 실행 파일을 찾지 못했어요: {exe}": {
        "en": "External separation executable not found: {exe}",
        "ja": "外部分離の実行ファイルが見つかりません: {exe}",
        "zh-Hans": "未找到外部分离可执行文件：{exe}",
    },
    "커스텀 스템 러너 시간이 초과됐어요 ({sec}초): {name}": {
        "en": "Custom stem runner timed out after {sec}s: {name}",
        "ja": "カスタムステムランナーがタイムアウトしました（{sec}秒）: {name}",
        "zh-Hans": "自定义分轨运行器超时（{sec} 秒）：{name}",
    },
    "커스텀 스템 러너가 실패했어요 (종료 코드 {code}): {detail}": {
        "en": "Custom stem runner failed (exit code {code}): {detail}",
        "ja": "カスタムステムランナーが失敗しました（終了コード {code}）: {detail}",
        "zh-Hans": "自定义分轨运行器失败（退出码 {code}）：{detail}",
    },
    "커스텀 스템 러너 실행 중 원본 오디오가 바뀌었어요.": {
        "en": "The original song audio changed while the custom stem runner was running.",
        "ja": "カスタムステムランナーの実行中に原曲オーディオが変更されました。",
        "zh-Hans": "自定义分轨运行器运行期间原曲音频发生了变更。",
    },
    "커스텀 스템 러너가 스템 오디오 파일을 만들지 않았어요.": {
        "en": "Custom stem runner produced no stem audio files.",
        "ja": "カスタムステムランナーがステム音声ファイルを出力しませんでした。",
        "zh-Hans": "自定义分轨运行器未生成任何分轨音频文件。",
    },
    "무손실 샘플 동기화 조건을 만족하지 않아 일반 외부 스템으로 가져옵니다.": {
        "en": "Lossless sample-lock verification did not pass; importing as standard external stems.",
        "ja": "ロスレス・サンプル同期の条件を満たさなかったため、通常の外部ステムとして取り込みます。",
        "zh-Hans": "未满足无损采样锁定条件，将作为普通外部分轨导入。",
    },
    "상업 사용 여부(commercial_cleared)는 true 또는 false여야 해요.": {
        "en": "commercial_cleared must be true or false.",
        "ja": "commercial_cleared は true または false である必要があります。",
        "zh-Hans": "commercial_cleared 必须为 true 或 false。",
    },
    "이 버전이 지원하지 않는 커스텀 러너 설정 버전이에요: {version}": {
        "en": "This custom runner config version is not supported: {version}",
        "ja": "このカスタムランナー設定バージョンはサポートされていません: {version}",
        "zh-Hans": "不支持此自定义运行器配置版本：{version}",
    },
    "외부 분리 실행 파일을 실행하지 못했어요: {error}": {
        "en": "Couldn't start external separation executable: {error}",
        "ja": "外部分離の実行ファイルを開始できませんでした: {error}",
        "zh-Hans": "无法启动外部分离可执行文件：{error}",
    },
    "상업 이용 확인(commercial_cleared)은 MCP 에이전트가 아닌 앱이나 CLI에서 사용자가 직접 지정해야 해요.": {
        "en": "commercial_cleared must be confirmed by the user in the app or CLI, not by an MCP agent.",
        "ja": "commercial_cleared は MCP エージェントではなく、アプリまたは CLI でユーザーが直接指定する必要があります。",
        "zh-Hans": "commercial_cleared 必须由用户在应用或 CLI 中亲自确认，不能由 MCP 代理设置。",
    },
    "모델 내려받는 중… ({name}, 약 {mb} MB)": {
        "en": "Downloading model… ({name}, about {mb} MB)",
        "ja": "モデルをダウンロード中…（{name}、約 {mb} MB）",
        "zh-Hans": "正在下载模型…（{name}，约 {mb} MB）",
    },
    "마커 {marks}의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.": {
        "en": "The fixes for markers {marks} are missing. Rebuild them or choose the original before saving.",
        "ja": "マーカー {marks} の修正版がありません。保存する前に作り直すか、元の音に戻してください。",
        "zh-Hans": "标记 {marks} 的修正版文件缺失。请重新生成或选用原版后再保存。",
    },
    "마커 {marks}의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 그 마커에서 다시 만든 뒤 저장하거나, 예전 수정본 그대로 저장하려면 그렇게 고른 뒤 다시 시도해 주세요.": {
        "en": "Marker {marks} moved or changed after its effect fix was made, and the fix was not made again. Remake it on that marker before saving, or choose to keep the old fix as it is and try again.",
        "ja": "マーカー {marks} の位置または設定が変わった後、エフェクト修正版が作り直されていません。そのマーカーで作り直してから保存するか、以前の修正版のまま保存することを選んでからもう一度試してください。",
        "zh-Hans": "标记 {marks} 的位置或设置变更后，效果修正版尚未重新生成。请先在该标记上重新生成再保存，或选择按旧修正版保存后重试。",
    },
    "DeFormer 소스 압축 구조가 예상과 달라요.": {
        "en": "The DeFormer source archive layout is not what was expected.",
        "ja": "DeFormer のソースアーカイブ構成が想定と異なります。",
        "zh-Hans": "DeFormer 源码压缩包结构与预期不符。",
    },
    "uv를 찾지 못했어요. 먼저 uv를 설치한 뒤 다시 시도해 주세요.": {
        "en": "Could not find uv. Install uv first and try again.",
        "ja": "uv が見つかりませんでした。先に uv をインストールしてからもう一度お試しください。",
        "zh-Hans": "未找到 uv。请先安装 uv 后重试。",
    },
    "내려받은 uv 압축 파일에서 실행 파일을 찾지 못했어요.": {
        "en": "Could not find the uv executable in the downloaded archive.",
        "ja": "ダウンロードした uv アーカイブ内に実行ファイルが見つかりませんでした。",
        "zh-Hans": "在下载的 uv 压缩包中未找到可执行文件。",
    },
    "내려받은 파일이 허용 크기를 넘었어요: {name}": {
        "en": "The downloaded file exceeded the allowed size: {name}",
        "ja": "ダウンロードしたファイルが許容サイズを超えました：{name}",
        "zh-Hans": "下载的文件超出允许大小：{name}",
    },
    "보안되지 않은 다운로드 주소는 사용할 수 없어요: {url}": {
        "en": "An insecure download URL is not allowed: {url}",
        "ja": "安全でないダウンロード URL は使用できません：{url}",
        "zh-Hans": "不允许使用不安全的下载地址：{url}",
    },
    "설치 작업 시간이 초과됐어요 ({cmd})": {
        "en": "The install step timed out ({cmd})",
        "ja": "インストール処理がタイムアウトしました（{cmd}）",
        "zh-Hans": "安装步骤已超时（{cmd}）",
    },
    "설치는 끝났지만 실행 파일을 찾지 못했어요: {path}": {
        "en": "Installation finished, but the executable was not found: {path}",
        "ja": "インストールは完了しましたが実行ファイルが見つかりませんでした：{path}",
        "zh-Hans": "安装已完成，但未找到可执行文件：{path}",
    },
    "알 수 없는 외부 러너예요: {id}": {
        "en": "Unknown external runner: {id}",
        "ja": "不明な外部ランナーです：{id}",
        "zh-Hans": "未知的外部运行器：{id}",
    },
    "압축 파일에 안전하지 않은 경로가 있어요: {name}": {
        "en": "The archive contains an unsafe path: {name}",
        "ja": "アーカイブに安全でないパスが含まれています：{name}",
        "zh-Hans": "压缩包中包含不安全的路径：{name}",
    },
    "압축 파일에 허용되지 않는 항목이 있어요: {name}": {
        "en": "The archive contains a disallowed entry: {name}",
        "ja": "アーカイブに許可されていない項目が含まれています：{name}",
        "zh-Hans": "压缩包中包含不允许的条目：{name}",
    },
    "압축 파일을 읽지 못했어요: {name}": {
        "en": "Could not read archive entry: {name}",
        "ja": "アーカイブ内の項目を読み込めませんでした：{name}",
        "zh-Hans": "无法读取压缩包条目：{name}",
    },
    "압축 파일이 비어 있어요: {name}": {
        "en": "The archive is empty: {name}",
        "ja": "アーカイブが空です：{name}",
        "zh-Hans": "压缩包为空：{name}",
    },
    "외부 러너 설치 명령이 실패했어요 (종료 코드 {code}): {detail}": {
        "en": "The external runner install command failed (exit code {code}): {detail}",
        "ja": "外部ランナーのインストールコマンドが失敗しました（終了コード {code}）：{detail}",
        "zh-Hans": "外部运行器安装命令失败（退出码 {code}）：{detail}",
    },
    "외부 러너 설치를 취소했어요": {
        "en": "Cancelled external runner installation",
        "ja": "外部ランナーのインストールを中止しました",
        "zh-Hans": "已取消安装外部运行器",
    },
    "외부 러너의 이용 약관과 라이선스 안내에 동의해야 설치할 수 있어요.": {
        "en": "You must accept the external runner's terms and licence notice to install it.",
        "ja": "インストールするには外部ランナーの利用規約とライセンス案内に同意する必要があります。",
        "zh-Hans": "必须同意外部运行器的条款和许可证说明才能安装。",
    },
    "이 빌드에서는 비상업 전용 외부 러너 설치가 비활성화되어 있어요.": {
        "en": "Installing non-commercial external runners is disabled in this build.",
        "ja": "このビルドでは非商用専用の外部ランナーのインストールは無効になっています。",
        "zh-Hans": "此版本已禁用非商业专用外部运行器的安装。",
    },
    "파일 무결성 검사에 실패했어요 ({name}): 예상 {exp}, 실제 {got}": {
        "en": "File integrity check failed ({name}): expected {exp}, got {got}",
        "ja": "ファイルの整合性チェックに失敗しました（{name}）：期待値 {exp}、実際 {got}",
        "zh-Hans": "文件完整性校验失败（{name}）：预期 {exp}，实际 {got}",
    },
    "비상업·연구 전용 조건에 동의해야 설치할 수 있어요: {id}": {
        "en": "You must accept the non-commercial / research-only terms to install it: {id}",
        "ja": "インストールするには非商用・研究専用の条件に同意する必要があります：{id}",
        "zh-Hans": "必须同意非商业/仅限研究的条款才能安装：{id}",
    },
    "외부 러너를 등록할 빈 ID를 찾지 못했어요: {id}": {
        "en": "Could not find a free ID to register the external runner: {id}",
        "ja": "外部ランナーを登録できる空き ID が見つかりませんでした：{id}",
        "zh-Hans": "找不到可用于注册外部运行器的空闲 ID：{id}",
    },
    "{name} 내려받는 중… {pct}% ({mb} MB)": {
        "en": "Downloading {name}… {pct}% ({mb} MB)",
        "ja": "{name} をダウンロード中… {pct}%（{mb} MB）",
        "zh-Hans": "正在下载 {name}… {pct}%（{mb} MB）",
    },
    "{name} 내려받는 중… {mb} MB": {
        "en": "Downloading {name}… {mb} MB",
        "ja": "{name} をダウンロード中… {mb} MB",
        "zh-Hans": "正在下载 {name}… {mb} MB",
    },
    "{name} 연결이 끊겨 이어서 다시 받아요… ({mb} MB 받음)": {
        "en": "Connection interrupted while downloading {name}; resuming… ({mb} MB received)",
        "ja": "{name} の接続が切れたため、続きから再開します…（{mb} MB 取得済み）",
        "zh-Hans": "下载 {name} 时连接中断，正在断点续传…（已下载 {mb} MB）",
    },
    "{name} 응답이 지연돼 다시 시도해요… ({attempt}/{total})": {
        "en": "No response yet for {name}; retrying… ({attempt}/{total})",
        "ja": "{name} の応答が遅れているため再試行します…（{attempt}/{total}）",
        "zh-Hans": "{name} 响应延迟，正在重试…（{attempt}/{total}）",
    },
    "{name} 내려받기가 시간 초과로 중단됐어요. 네트워크 상태를 확인한 뒤 다시 시도해 주세요.": {
        "en": "Downloading {name} timed out. Check your network connection and try again.",
        "ja": "{name} のダウンロードがタイムアウトしました。ネットワーク状態を確認してからもう一度お試しください。",
        "zh-Hans": "下载 {name} 超时已中断。请检查网络连接后重试。",
    },
    "보안 연결(SSL) 인증서를 확인하지 못해 {name} 파일을 내려받지 못했어요. 시스템 날짜·시간이나 네트워크 보안 설정을 확인해 주세요.": {
        "en": "Could not verify the secure (SSL) certificate while downloading {name}. Check your system date/time or network security settings.",
        "ja": "安全な接続（SSL）の証明書を確認できず、{name} をダウンロードできませんでした。システムの日時やネットワークのセキュリティ設定を確認してください。",
        "zh-Hans": "无法验证安全连接（SSL）证书，未能下载 {name}。请检查系统日期和时间或网络安全设置。",
    },
    "다운로드 서버에서 {name} 파일을 찾거나 접근할 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.": {
        "en": "Could not find or access {name} on the download server (HTTP {code}). Please try again later.",
        "ja": "ダウンロードサーバーで {name} が見つからないかアクセスできませんでした（HTTP {code}）。しばらくしてからもう一度お試しください。",
        "zh-Hans": "无法在下载服务器上找到或访问 {name}（HTTP {code}）。请稍后重试。",
    },
    "다운로드 서버 요청이 몰려 {name} 파일을 잠시 받을 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.": {
        "en": "The download server is busy right now, so {name} couldn't be downloaded (HTTP {code}). Please try again shortly.",
        "ja": "ダウンロードサーバーへのアクセスが集中しているため、{name} を一時的に取得できませんでした（HTTP {code}）。しばらくしてからもう一度お試しください。",
        "zh-Hans": "下载服务器当前请求过多，暂时无法下载 {name}（HTTP {code}）。请稍后重试。",
    },
    "다운로드 서버 응답이 불안정해 {name} 파일을 받지 못했어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.": {
        "en": "The download server returned an unstable response while fetching {name} (HTTP {code}). Please try again shortly.",
        "ja": "ダウンロードサーバーの応答が不安定なため、{name} を取得できませんでした（HTTP {code}）。しばらくしてからもう一度お試しください。",
        "zh-Hans": "下载服务器响应不稳定，未能下载 {name}（HTTP {code}）。请稍后重试。",
    },
    "다운로드 서버 주소를 찾지 못해 {name} 파일을 내려받지 못했어요. 인터넷 연결이나 DNS 설정을 확인해 주세요.": {
        "en": "Could not look up the download server address for {name}. Check your internet connection or DNS settings.",
        "ja": "ダウンロードサーバーのアドレスが見つからず、{name} をダウンロードできませんでした。インターネット接続や DNS 設定を確認してください。",
        "zh-Hans": "无法解析下载服务器地址，未能下载 {name}。请检查网络连接或 DNS 设置。",
    },
    "네트워크 연결이 끊겨 {name} 파일을 끝까지 내려받지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도해 주세요.": {
        "en": "The network connection dropped before {name} finished downloading. Check your internet connection and try again.",
        "ja": "ネットワーク接続が切れたため、{name} を最後までダウンロードできませんでした。インターネット接続を確認してからもう一度お試しください。",
        "zh-Hans": "网络连接中断，未能完成下载 {name}。请检查网络连接后重试。",
    },
    "저장 공간이 부족해 {name} 파일을 내려받지 못했어요. 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.": {
        "en": "Not enough disk space to download {name}. Free up some space and try again.",
        "ja": "空き容量が不足しているため {name} をダウンロードできませんでした。ディスクの空き容量を確保してからもう一度お試しください。",
        "zh-Hans": "磁盘空间不足，无法下载 {name}。请清理空间后重试。",
    },
    "{name} 파일을 저장하지 못했어요. 폴더 권한이나 저장 공간을 확인해 주세요.": {
        "en": "Could not save {name}. Check folder permissions and available disk space.",
        "ja": "{name} を保存できませんでした。フォルダの権限や空き容量を確認してください。",
        "zh-Hans": "无法保存 {name}。请检查文件夹权限和可用磁盘空间。",
    },
    "압축 파일을 풀지 못했어요 ({name}). 다시 시도해 주세요.": {
        "en": "Could not extract the archive ({name}). Please try again.",
        "ja": "アーカイブを展開できませんでした（{name}）。もう一度お試しください。",
        "zh-Hans": "无法解压文件（{name}）。请重试。",
    },
    "저장 공간이 부족해 외부 러너 패키지를 설치하지 못했어요. 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.": {
        "en": "Not enough disk space to install the external runner packages. Free up some space and try again.",
        "ja": "空き容量が不足しているため、外部ランナーのパッケージをインストールできませんでした。ディスクの空き容量を確保してからもう一度お試しください。",
        "zh-Hans": "磁盘空间不足，无法安装外部运行器软件包。请清理空间后重试。",
    },
    "패키지 빌드에 필요한 Xcode Command Line Tools를 찾지 못했어요. 터미널에서 xcode-select --install을 실행한 뒤 다시 시도해 주세요.": {
        "en": "Could not find the Xcode Command Line Tools needed to build packages. Run xcode-select --install in Terminal and try again.",
        "ja": "パッケージのビルドに必要な Xcode Command Line Tools が見つかりませんでした。ターミナルで xcode-select --install を実行してからもう一度お試しください。",
        "zh-Hans": "未找到构建软件包所需的 Xcode Command Line Tools。请在终端运行 xcode-select --install 后重试。",
    },
    "패키지를 내려받는 중 네트워크 연결이 불안정하거나 시간이 초과됐어요. 인터넷 연결을 확인한 뒤 다시 시도해 주세요.": {
        "en": "The network connection became unstable or timed out while downloading packages. Check your internet connection and try again.",
        "ja": "パッケージのダウンロード中にネットワーク接続が不安定になったか、タイムアウトしました。インターネット接続を確認してからもう一度お試しください。",
        "zh-Hans": "下载软件包时网络连接不稳定或超时。请检查网络连接后重试。",
    },
    "저장 공간이 부족해 압축 파일을 풀지 못했어요 ({name}). 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.": {
        "en": "Not enough disk space to extract the archive ({name}). Free up some space and try again.",
        "ja": "空き容量が不足しているためアーカイブを展開できませんでした（{name}）。ディスクの空き容量を確保してからもう一度お試しください。",
        "zh-Hans": "磁盘空间不足，无法解压文件（{name}）。请清理空间后重试。",
    },
    "패키지 다운로드 응답이 지연돼 다시 시도하고 있어요…": {
        "en": "Package download stalled; retrying…",
        "ja": "パッケージのダウンロード応答が遅れているため再試行しています…",
        "zh-Hans": "软件包下载响应延迟，正在重试…",
    },
    "패키지 내려받는 중… ({pkg})": {
        "en": "Downloading package… ({pkg})",
        "ja": "パッケージをダウンロード中…（{pkg}）",
        "zh-Hans": "正在下载软件包…（{pkg}）",
    },
    "패키지 내려받는 중…": {
        "en": "Downloading packages…",
        "ja": "パッケージをダウンロード中…",
        "zh-Hans": "正在下载软件包…",
    },
    "필요한 패키지 버전을 확인하는 중…": {
        "en": "Resolving required package versions…",
        "ja": "必要なパッケージのバージョンを確認中…",
        "zh-Hans": "正在解析所需软件包版本…",
    },
    "패키지를 이 컴퓨터에 맞게 빌드하는 중…": {
        "en": "Building packages for this computer…",
        "ja": "このコンピュータ向けにパッケージをビルド中…",
        "zh-Hans": "正在为此电脑构建软件包…",
    },
    "격리 가상환경에 패키지 설치하는 중…": {
        "en": "Installing packages into the isolated environment…",
        "ja": "分離された仮想環境にパッケージをインストール中…",
        "zh-Hans": "正在将软件包安装到隔离虚拟环境中…",
    },
    "보안 연결(SSL) 인증서를 확인하지 못해 외부 러너 패키지를 설치하지 못했어요. 시스템 날짜·시간이나 네트워크 보안 설정을 확인해 주세요.": {
        "en": "Could not verify the secure (SSL) certificate while installing external runner packages. Check your system date/time or network security settings.",
        "ja": "安全な接続（SSL）の証明書を確認できず、外部ランナーのパッケージをインストールできませんでした。システムの日時やネットワークのセキュリティ設定を確認してください。",
        "zh-Hans": "无法验证安全连接（SSL）证书，未能安装外部运行器软件包。请检查系统日期和时间或网络安全设置。",
    },
    "파일 접근 권한이 없거나 읽기 전용 폴더여서 외부 러너 패키지를 설치하지 못했어요. 폴더 권한을 확인한 뒤 다시 시도해 주세요.": {
        "en": "Could not install external runner packages due to insufficient permissions or a read-only folder. Check folder permissions and try again.",
        "ja": "アクセス権限がないか読み取り専用フォルダのため、外部ランナーのパッケージをインストールできませんでした。フォルダの権限を確認してからもう一度お試しください。",
        "zh-Hans": "由于权限不足或文件夹为只读，未能安装外部运行器软件包。请检查文件夹权限后重试。",
    },
    "패키지 서버 요청이 몰려 잠시 설치할 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.": {
        "en": "The package server is busy right now, so installation couldn't finish (HTTP {code}). Please try again shortly.",
        "ja": "パッケージサーバーへのアクセスが集中しているため、一時的にインストールできませんでした（HTTP {code}）。しばらくしてからもう一度お試しください。",
        "zh-Hans": "软件包服务器当前请求过多，暂时无法完成安装（HTTP {code}）。请稍后重试。",
    },
    "패키지 서버에서 파일을 찾거나 접근할 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.": {
        "en": "Could not find or access the package on the server (HTTP {code}). Please try again later.",
        "ja": "パッケージサーバーでファイルが見つからないかアクセスできませんでした（HTTP {code}）。しばらくしてからもう一度お試しください。",
        "zh-Hans": "无法在软件包服务器上找到或访问文件（HTTP {code}）。请稍后重试。",
    },
    "패키지 서버 응답이 불안정해 설치하지 못했어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.": {
        "en": "The package server returned an unstable response (HTTP {code}). Please try again shortly.",
        "ja": "パッケージサーバーの応答が不安定なためインストールできませんでした（HTTP {code}）。しばらくしてからもう一度お試しください。",
        "zh-Hans": "软件包服务器响应不稳定，未能完成安装（HTTP {code}）。请稍后重试。",
    },
    "패키지 서버 주소를 찾지 못해 설치하지 못했어요. 인터넷 연결이나 DNS 설정을 확인해 주세요.": {
        "en": "Could not look up the package server address. Check your internet connection or DNS settings.",
        "ja": "パッケージサーバーのアドレスが見つからずインストールできませんでした。インターネット接続や DNS 設定を確認してください。",
        "zh-Hans": "无法解析软件包服务器地址，未能完成安装。请检查网络连接或 DNS 设置。",
    },
    "외부 러너 패키지를 빌드하지 못했어요. 개발 도구와 네트워크 상태를 확인한 뒤 다시 시도해 주세요.": {
        "en": "Could not build the external runner packages. Check your developer tools and network connection, then try again.",
        "ja": "外部ランナーのパッケージをビルドできませんでした。開発ツールとネットワーク状態を確認してからもう一度お試しください。",
        "zh-Hans": "未能构建外部运行器软件包。请检查开发工具和网络状态后重试。",
    },
    "외부 러너 패키지를 설치하지 못했어요 (종료 코드 {code}). 네트워크와 저장 공간을 확인한 뒤 다시 시도해 주세요.": {
        "en": "Could not install the external runner packages (exit code {code}). Check your network and available disk space, then try again.",
        "ja": "外部ランナーのパッケージをインストールできませんでした（終了コード {code}）。ネットワークと空き容量を確認してからもう一度お試しください。",
        "zh-Hans": "未能安装外部运行器软件包（退出码 {code}）。请检查网络和可用磁盘空间后重试。",
    },
    "AFTERTAKE_UV가 가리키는 uv 실행 파일이 없어요: {path}": {
        "en": "AFTERTAKE_UV does not point to a uv executable: {path}",
        "ja": "AFTERTAKE_UV が指す uv 実行ファイルがありません：{path}",
        "zh-Hans": "AFTERTAKE_UV 指向的 uv 可执行文件不存在：{path}",
    },
    "uv {version} 도구를 내려받는 중…": {
        "en": "Downloading the uv {version} tool…",
        "ja": "uv {version} ツールをダウンロード中…",
        "zh-Hans": "正在下载 uv {version} 工具…",
    },
    "{name}는 설치 중 일부 패키지를 소스에서 빌드해야 해요. 터미널에서 xcode-select --install로 Xcode Command Line Tools를 설치한 뒤 다시 시도해 주세요.": {
        "en": "{name} builds some packages from source while installing. Install the Xcode Command Line Tools with xcode-select --install in Terminal, then try again.",
        "ja": "{name} はインストール中に一部のパッケージをソースからビルドします。ターミナルで xcode-select --install を実行して Xcode Command Line Tools をインストールしてから、もう一度お試しください。",
        "zh-Hans": "{name} 在安装时需要从源代码构建部分软件包。请在终端运行 xcode-select --install 安装 Xcode Command Line Tools，然后重试。",
    },
    "격리 가상환경 만드는 중… ({group})": {
        "en": "Creating the isolated environment… ({group})",
        "ja": "分離された仮想環境を作成中…（{group}）",
        "zh-Hans": "正在创建隔离的虚拟环境…（{group}）",
    },
    "DeFormer 공식 소스 내려받는 중…": {
        "en": "Downloading the official DeFormer source…",
        "ja": "DeFormer の公式ソースをダウンロード中…",
        "zh-Hans": "正在下载 DeFormer 官方源代码…",
    },
    "DeFormer 패키지 설치 중… (PyTorch 포함으로 몇 분 걸릴 수 있어요)": {
        "en": "Installing the DeFormer package… (PyTorch included, this can take a few minutes)",
        "ja": "DeFormer パッケージをインストール中…（PyTorch を含むため数分かかることがあります）",
        "zh-Hans": "正在安装 DeFormer 软件包…（包含 PyTorch，可能需要几分钟）",
    },
    "체크포인트 무결성이 맞지 않아 다시 내려받아요: {name}": {
        "en": "The checkpoint failed its integrity check; downloading it again: {name}",
        "ja": "チェックポイントの整合性が一致しないため再ダウンロードします：{name}",
        "zh-Hans": "检查点完整性校验不符，正在重新下载：{name}",
    },
    "DeFormer 체크포인트 내려받는 중… ({name})": {
        "en": "Downloading the DeFormer checkpoint… ({name})",
        "ja": "DeFormer のチェックポイントをダウンロード中…（{name}）",
        "zh-Hans": "正在下载 DeFormer 检查点…（{name}）",
    },
    "{name} 설치 중… (몇 분 걸릴 수 있어요)": {
        "en": "Installing {name}… (this can take a few minutes)",
        "ja": "{name} をインストール中…（数分かかることがあります）",
        "zh-Hans": "正在安装 {name}…（可能需要几分钟）",
    },
    "직접 등록한 러너 ‘{id}’는 그대로 두고 ‘{new}’로 등록해요.": {
        "en": "Keeping your own runner ‘{id}’ and registering this one as ‘{new}’.",
        "ja": "手動で登録したランナー「{id}」はそのまま残し、「{new}」として登録します。",
        "zh-Hans": "保留你手动注册的运行器“{id}”，并将此运行器注册为“{new}”。",
    },
    "설치 완료: {name}": {
        "en": "Installed: {name}",
        "ja": "インストール完了：{name}",
        "zh-Hans": "安装完成：{name}",
    },
    "직접 고친 러너 ‘{id}’ 등록은 그대로 남겨요.": {
        "en": "Keeping the runner entry ‘{id}’ you edited.",
        "ja": "手動で変更したランナー「{id}」の登録はそのまま残します。",
        "zh-Hans": "保留你修改过的运行器“{id}”的注册信息。",
    },
    "제거 완료: {name}": {
        "en": "Removed: {name}",
        "ja": "削除完了：{name}",
        "zh-Hans": "已移除：{name}",
    },
    "가져온 스템 구성({parts})이 원곡과 합이 맞는 2·4·6스템 세트와 일치하지 않아 샘플 동기화 검증을 할 수 없어요. 일반 외부 스템으로 가져오면 들어 보거나 비교할 수는 있지만 리테이크·음정 수정에는 쓸 수 없어요.": {
        "en": "These stems ({parts}) are not a 2-, 4- or 6-stem set that adds up to the song, so they cannot be verified sample for sample. Imported as ordinary external stems you can listen to and compare them, but not use them for retakes or pitch edits.",
        "ja": "取り込んだステム構成（{parts}）は原曲と合計が一致する 2・4・6 ステムのセットではないため、サンプル同期の検証ができません。通常の外部ステムとして取り込めば試聴や比較はできますが、リテイクや音程修正には使えません。",
        "zh-Hans": "导入的分轨组合（{parts}）不是与原曲相加一致的 2/4/6 分轨组，因此无法进行采样同步验证。作为普通外部分轨导入后可以试听和比较，但不能用于重录或音高修正。",
    },
    "DeFormer-M 12스템 (비상업·연구용)": {
        "en": "DeFormer-M 12 stems (non-commercial research)",
        "ja": "DeFormer-M 12ステム（非商用・研究用）",
        "zh-Hans": "DeFormer-M 12 分轨（非商业·研究用）",
    },
    "DeFormer-S 12스템 (비상업·경량)": {
        "en": "DeFormer-S 12 stems (non-commercial, light)",
        "ja": "DeFormer-S 12ステム（非商用・軽量）",
        "zh-Hans": "DeFormer-S 12 分轨（非商业·轻量）",
    },
    "audio-separator (MIT · 다중 모델)": {
        "en": "audio-separator (MIT · many models)",
        "ja": "audio-separator（MIT・複数モデル）",
        "zh-Hans": "audio-separator（MIT · 多模型）",
    },
    "Demucs CLI (연구용 가중치 · 비상업)": {
        "en": "Demucs CLI (research weights · non-commercial)",
        "ja": "Demucs CLI（研究用の重み・非商用）",
        "zh-Hans": "Demucs CLI（研究用权重 · 非商业）",
    },
    "12스템 → 최대 10레인 · 고품질": {
        "en": "12 stems → up to 10 lanes · high quality",
        "ja": "12ステム → 最大10レーン・高品質",
        "zh-Hans": "12 分轨 → 最多 10 条轨道 · 高质量",
    },
    "12스템 → 최대 10레인 · 경량": {
        "en": "12 stems → up to 10 lanes · light",
        "ja": "12ステム → 最大10レーン・軽量",
        "zh-Hans": "12 分轨 → 最多 10 条轨道 · 轻量",
    },
    "2~6+ 스템 · RoFormer/MDX": {
        "en": "2–6+ stems · RoFormer/MDX",
        "ja": "2〜6+ ステム・RoFormer/MDX",
        "zh-Hans": "2–6+ 分轨 · RoFormer/MDX",
    },
    "4·6스템 · htdemucs": {
        "en": "4 or 6 stems · htdemucs",
        "ja": "4・6ステム・htdemucs",
        "zh-Hans": "4/6 分轨 · htdemucs",
    },
    "모델별 상이 (실행 시 확인)": {
        "en": "Varies by model (check when you run it)",
        "ja": "モデルごとに異なる（実行時に確認）",
        "zh-Hans": "因模型而异（运行时确认）",
    },
    "드럼·베이스·보컬·피아노·어쿠스틱/일렉 기타·관악·건반·현악 등 12개 소리로 나누고, AfterTake에는 최대 10개 레인으로 들어와요(기타·건반 세부 파트는 한 레인으로 합쳐요). 샘플 단위로 맞춰지지 않아 리테이크·음정 수정에는 쓸 수 없고, Apple Silicon에서는 Metal(MPS) GPU 가속으로 실행돼요. 코드와 가중치 모두 CC-BY-NC-4.0 비상업·연구용입니다.": {
        "en": "Splits a song into 12 sounds such as drums, bass, vocals, piano, acoustic/electric guitar, winds, keys and strings; in AfterTake they arrive as up to 10 lanes (guitar and keyboard sub-parts share one lane). They are not sample-locked, so they cannot be used for retakes or pitch edits, and on Apple silicon it runs with Metal (MPS) GPU acceleration. Code and weights are both CC-BY-NC-4.0, non-commercial research only.",
        "ja": "ドラム・ベース・ボーカル・ピアノ・アコースティック/エレキギター・管楽器・鍵盤・弦楽器など 12 の音に分け、AfterTake には最大 10 レーンとして入ります（ギターと鍵盤の細かいパートは 1 レーンにまとめます）。サンプル単位で一致しないためリテイクや音程修正には使えず、Apple シリコンでは Metal（MPS）GPU アクセラレーションで動作します。コードと重みはどちらも CC-BY-NC-4.0 の非商用・研究用です。",
        "zh-Hans": "将歌曲分为鼓、贝斯、人声、钢琴、原声/电吉他、管乐、键盘、弦乐等 12 种声音，在 AfterTake 中最多显示为 10 条轨道（吉他和键盘的细分部分合并为一条）。由于不是采样级对齐，不能用于重录或音高修正；在 Apple 芯片上会启用 Metal（MPS）GPU 加速。代码和权重均为 CC-BY-NC-4.0，仅限非商业研究用途。",
    },
    "DeFormer의 경량 모델(46M)이에요. M 모델과 같은 가상환경을 함께 쓰고, 12개 소리를 최대 10개 레인으로 가져와요. 리테이크·음정 수정에는 쓸 수 없고 Apple Silicon에서는 Metal(MPS) GPU 가속으로 실행돼요. 코드와 가중치 모두 CC-BY-NC-4.0 비상업·연구용입니다.": {
        "en": "DeFormer's light model (46M). It shares the M model's environment and brings 12 sounds in as up to 10 lanes. It cannot be used for retakes or pitch edits, and on Apple silicon it runs with Metal (MPS) GPU acceleration. Code and weights are both CC-BY-NC-4.0, non-commercial research only.",
        "ja": "DeFormer の軽量モデル（46M）です。M モデルと同じ仮想環境を共有し、12 の音を最大 10 レーンとして取り込みます。リテイクや音程修正には使えず、Apple シリコンでは Metal（MPS）GPU アクセラレーションで動作します。コードと重みはどちらも CC-BY-NC-4.0 の非商用・研究用です。",
        "zh-Hans": "DeFormer 的轻量模型（46M）。与 M 模型共用同一虚拟环境，将 12 种声音最多导入为 10 条轨道。不能用于重录或音高修正，在 Apple 芯片上会启用 Metal（MPS）GPU 加速。代码和权重均为 CC-BY-NC-4.0，仅限非商业研究用途。",
    },
    "MIT 라이선스 외부 CLI예요. RoFormer·MDX 등 여러 체크포인트를 쓸 수 있고, 각 가중치의 라이선스는 모델마다 직접 확인해야 해요. 설치 중 diffq를 소스에서 빌드하므로 Xcode Command Line Tools가 필요해요.": {
        "en": "An MIT-licensed external CLI. It can use many checkpoints such as RoFormer and MDX; check each model's weights licence yourself. Installing it builds diffq from source, so it needs the Xcode Command Line Tools.",
        "ja": "MIT ライセンスの外部 CLI です。RoFormer・MDX など多くのチェックポイントを使え、各重みのライセンスはモデルごとにご自身で確認してください。インストール時に diffq をソースからビルドするため Xcode Command Line Tools が必要です。",
        "zh-Hans": "MIT 许可证的外部 CLI。可使用 RoFormer、MDX 等多种检查点，每个模型权重的许可证需自行确认。安装时会从源代码构建 diffq，因此需要 Xcode Command Line Tools。",
    },
    "PyTorch 기반 Demucs CLI예요. 코드는 MIT지만 htdemucs 등 공개 가중치는 연구·비상업 목적 전용(#327, MUSDB18)이라 상업 발매곡에는 쓸 수 없어요.": {
        "en": "The PyTorch-based Demucs CLI. The code is MIT, but its public weights such as htdemucs are for research and non-commercial use only (#327, MUSDB18), so do not use them for commercial releases.",
        "ja": "PyTorch ベースの Demucs CLI です。コードは MIT ですが、htdemucs などの公開重みは研究・非商用専用（#327、MUSDB18）のため、商用リリース曲には使えません。",
        "zh-Hans": "基于 PyTorch 的 Demucs CLI。代码为 MIT，但 htdemucs 等公开权重仅限研究和非商业用途（#327、MUSDB18），不能用于商业发行。",
    },
    "Stem Fission 실행에 필요한 패키지 설치 중… (PyTorch 포함으로 몇 분 걸릴 수 있어요)": {
        "en": "Installing the packages Stem Fission needs… (PyTorch included, this can take a few minutes)",
        "ja": "Stem Fission に必要なパッケージをインストール中…（PyTorch を含むため数分かかることがあります）",
        "zh-Hans": "正在安装 Stem Fission 所需的软件包…（包含 PyTorch，可能需要几分钟）",
    },
    "Stem Fission 공식 소스 내려받는 중…": {
        "en": "Downloading the official Stem Fission source…",
        "ja": "Stem Fission の公式ソースをダウンロード中…",
        "zh-Hans": "正在下载 Stem Fission 官方源代码…",
    },
    "Stem Fission 소스 압축 구조가 예상과 달라요.": {
        "en": "The Stem Fission source archive layout is not what was expected.",
        "ja": "Stem Fission のソースアーカイブ構成が想定と異なります。",
        "zh-Hans": "Stem Fission 源码压缩包结构与预期不符。",
    },
    "Stem Fission 라이선스 고지 파일이 예상과 달라요: {name}": {
        "en": "A Stem Fission licence notice is not what was expected: {name}",
        "ja": "Stem Fission のライセンス告知ファイルが想定と異なります：{name}",
        "zh-Hans": "Stem Fission 许可证声明文件与预期不符：{name}",
    },
    "Stem Fission 체크포인트 내려받는 중… ({name})": {
        "en": "Downloading the Stem Fission checkpoint… ({name})",
        "ja": "Stem Fission のチェックポイントをダウンロード中…（{name}）",
        "zh-Hans": "正在下载 Stem Fission 检查点…（{name}）",
    },
    "내려받은 체크포인트의 크기가 예상과 달라요: {name}": {
        "en": "The downloaded checkpoint is not the expected size: {name}",
        "ja": "ダウンロードしたチェックポイントのサイズが想定と異なります：{name}",
        "zh-Hans": "下载的检查点大小与预期不符：{name}",
    },
    "Stem Fission v1-Small 4스템 (MIT)": {
        "en": "Stem Fission v1-Small 4 stems (MIT)",
        "ja": "Stem Fission v1-Small 4ステム（MIT）",
        "zh-Hans": "Stem Fission v1-Small 4 分轨（MIT）",
    },
    "Stem Fission v1-Large 보컬 전용 2스템 (MIT)": {
        "en": "Stem Fission v1-Large vocals-only 2 stems (MIT)",
        "ja": "Stem Fission v1-Large ボーカル専用 2ステム（MIT）",
        "zh-Hans": "Stem Fission v1-Large 人声专用 2 分轨（MIT）",
    },
    "4스템 · 보컬/드럼/베이스/그 밖": {
        "en": "4 stems · vocals/drums/bass/other",
        "ja": "4ステム・ボーカル/ドラム/ベース/その他",
        "zh-Hans": "4 分轨 · 人声/鼓/贝斯/其他",
    },
    "2스템 · 보컬/반주": {
        "en": "2 stems · vocals/instrumental",
        "ja": "2ステム・ボーカル/伴奏",
        "zh-Hans": "2 分轨 · 人声/伴奏",
    },
    "MIT (Meta / PupuM2D 고지 포함 · 학습 음원 미확인)": {
        "en": "MIT (Meta / PupuM2D notices included · training audio unverified)",
        "ja": "MIT（Meta / PupuM2D の告知を含む・学習音源は未確認）",
        "zh-Hans": "MIT（含 Meta / PupuM2D 声明 · 训练音频未经核实）",
    },
    "Meta가 MIT로 공개한 Stem Fission의 작은 모델로 보컬·드럼·베이스·그 밖 4개로 나눠요. 합이 원곡과 샘플 단위로 맞는지 확인한 뒤에만 가져와요. 학습에 쓴 음원은 공개되지 않아 확인되지 않았고, Meta의 공식 제품이 아니에요.": {
        "en": "Splits a song into vocals, drums, bass and other with the small model of Stem Fission, which Meta published under MIT. The stems are imported only after AfterTake checks that they add up to the song sample for sample. The training audio is undisclosed and unverified, and this is not an official Meta product.",
        "ja": "Meta が MIT で公開した Stem Fission の小さいモデルで、ボーカル・ドラム・ベース・その他の 4 つに分けます。合計が原曲とサンプル単位で一致することを確認してから取り込みます。学習に使われた音源は非公開で未確認です。Meta の公式製品ではありません。",
        "zh-Hans": "使用 Meta 以 MIT 许可证公开的 Stem Fission 小模型，将歌曲分为人声、鼓、贝斯和其他 4 条分轨。只有在确认各分轨相加与原曲逐采样一致后才会导入。训练所用音频未公开，未经核实；这不是 Meta 的官方产品。",
    },
    "Stem Fission의 큰 모델로 보컬만 뽑고, 원곡에서 보컬을 뺀 나머지를 반주로 만들어요. 작은 모델과 가상환경을 함께 쓰고, CPU에서는 오래 걸려요. 학습에 쓴 음원은 공개되지 않아 확인되지 않았고, Meta의 공식 제품이 아니에요.": {
        "en": "Extracts only the vocals with the large model of Stem Fission and makes the instrumental from the song minus those vocals. It shares the small model's environment and takes long on a CPU. The training audio is undisclosed and unverified, and this is not an official Meta product.",
        "ja": "Stem Fission の大きいモデルでボーカルだけを抜き出し、原曲からボーカルを引いた残りを伴奏にします。小さいモデルと仮想環境を共有し、CPU では時間がかかります。学習に使われた音源は非公開で未確認です。Meta の公式製品ではありません。",
        "zh-Hans": "使用 Stem Fission 大模型只提取人声，再用原曲减去人声得到伴奏。与小模型共用同一虚拟环境，在 CPU 上耗时较长。训练所用音频未公开，未经核实；这不是 Meta 的官方产品。",
    },
    "스템 오디오에 손상된 샘플(NaN/Inf)이 있어요: {name}": {
        "en": "Stem audio contains invalid samples (NaN/Inf): {name}",
        "ja": "ステム音声に破損したサンプル（NaN/Inf）が含まれています: {name}",
        "zh-Hans": "分轨音频包含损坏的采样（NaN/Inf）：{name}",
    },
    "CUDA 가속 PyTorch 패키지를 확인하지 못했어요 ({ver}). 네트워크 상태를 확인한 뒤 다시 시도해 주세요.": {
        "en": "Couldn't verify the CUDA PyTorch build ({ver}). Check your network connection and try again.",
        "ja": "CUDA 対応 PyTorch パッケージを確認できませんでした ({ver})。ネットワーク接続を確認してもう一度お試しください。",
        "zh-Hans": "无法确认 CUDA 加速版 PyTorch 包 ({ver})。请检查网络后重试。",
    },
    "이전 러너 전환 복구가 끝나지 않았어요 ({group}). 실행 중인 작업이나 디스크 공간을 확인한 뒤 다시 시도해 주세요.": {
        "en": "Previous runner switch recovery hasn't finished ({group}). Check running tasks or free disk space and try again.",
        "ja": "前回のランナー切り替え復旧が完了していません（{group}）。実行中の作業や空き容量を確認してからもう一度お試しください。",
        "zh-Hans": "上一次运行器切换恢复尚未完成（{group}）。请检查正在运行的任务或磁盘空间后重试。",
    },
    "설치는 저장됐지만 이전 가상환경 정리가 끝나지 않았어요 ({group}). 실행 중인 작업이나 폴더 점유를 확인한 뒤 다시 시도해 주세요.": {
        "en": "The install was saved, but cleaning up the previous environment hasn't finished ({group}). Check running tasks or locked folders and try again.",
        "ja": "インストールは保存されましたが、以前の仮想環境の整理が完了していません（{group}）。実行中の作業やフォルダの使用状況を確認してもう一度お試しください。",
        "zh-Hans": "安装已保存，但旧虚拟环境的清理尚未完成（{group}）。请检查正在运行的任务或文件夹占用后重试。",
    },
    "SRT 타임스탬프가 올바르지 않아요.": {
        "en": "Invalid SRT timestamp.",
        "ja": "SRT のタイムスタンプが正しくありません。",
        "zh-Hans": "SRT 时间戳格式无效。",
    },
    "lyrics.json 형식이 올바르지 않아요.": {
        "en": "Invalid lyrics.json format.",
        "ja": "lyrics.json の形式が正しくありません。",
        "zh-Hans": "lyrics.json 格式无效。",
    },
    "지원하지 않는 lyrics.json 버전이에요.": {
        "en": "Unsupported lyrics.json version.",
        "ja": "対応していない lyrics.json のバージョンです。",
        "zh-Hans": "不支持的 lyrics.json 版本。",
    },
    "lyrics.json에 lines 목록이 없어요.": {
        "en": "lyrics.json is missing a lines list.",
        "ja": "lyrics.json に lines の一覧がありません。",
        "zh-Hans": "lyrics.json 缺少 lines 列表。",
    },
    "가사 줄 수가 너무 많아요(최대 {n}줄).": {
        "en": "Too many lyric lines (max {n}).",
        "ja": "歌詞の行数が多すぎます（最大 {n} 行）。",
        "zh-Hans": "歌词行数过多（最多 {n} 行）。",
    },
    "불러올 가사 줄이 없어요.": {
        "en": "No lyric lines found to import.",
        "ja": "読み込む歌詞の行がありません。",
        "zh-Hans": "没有可导入的歌词行。",
    },
    "Suno 정렬 결과에 words 목록이 없습니다.": {
        "en": "The Suno alignment result has no words list.",
        "ja": "Suno の整列結果に words の一覧がありません。",
        "zh-Hans": "Suno 对齐结果中没有 words 列表。",
    },
    "Suno 정렬 결과에 단어 타이밍이 없습니다.": {
        "en": "The Suno alignment result has no word timings.",
        "ja": "Suno の整列結果に単語タイミングがありません。",
        "zh-Hans": "Suno 对齐结果中没有单词时间戳。",
    },
    "가사 파일을 찾지 못했어요: {path}": {
        "en": "Couldn't find the lyrics file: {path}",
        "ja": "歌詞ファイルが見つかりません: {path}",
        "zh-Hans": "找不到歌词文件：{path}",
    },
    "가사 파일을 읽지 못했어요: {path}": {
        "en": "Couldn't read the lyrics file: {path}",
        "ja": "歌詞ファイルを読み込めませんでした: {path}",
        "zh-Hans": "无法读取歌词文件：{path}",
    },
    "가사 파일이 너무 커요(최대 10 MB): {path}": {
        "en": "The lyrics file is too large (max 10 MB): {path}",
        "ja": "歌詞ファイルが大きすぎます（最大 10 MB）: {path}",
        "zh-Hans": "歌词文件过大（最大 10 MB）：{path}",
    },
    "가사 파일은 UTF-8 텍스트여야 해요: {path}": {
        "en": "The lyrics file must be UTF-8 text: {path}",
        "ja": "歌詞ファイルは UTF-8 テキストである必要があります: {path}",
        "zh-Hans": "歌词文件必须是 UTF-8 文本：{path}",
    },
    "가사 JSON을 읽지 못했어요: {path}": {
        "en": "Couldn't parse lyrics JSON: {path}",
        "ja": "歌詞 JSON を読み込めませんでした: {path}",
        "zh-Hans": "无法解析歌词 JSON：{path}",
    },
    "지원하지 않는 가사 JSON 형식이에요: {path}": {
        "en": "Unsupported lyrics JSON format: {path}",
        "ja": "対応していない歌詞 JSON 形式です: {path}",
        "zh-Hans": "不支持的歌词 JSON 格式：{path}",
    },
    "지원하지 않는 가사 파일 형식이에요: {path}": {
        "en": "Unsupported lyrics file format: {path}",
        "ja": "対応していない歌詞ファイル形式です: {path}",
        "zh-Hans": "不支持的歌词文件格式：{path}",
    },
    "비트 프로젝트에는 가사를 넣을 수 없어요: {slug}": {
        "en": "Can't attach lyrics to a beat project: {slug}",
        "ja": "ビートプロジェクトには歌詞を追加できません: {slug}",
        "zh-Hans": "无法将歌词添加到节拍项目：{slug}",
    },
    "가사 {lines}줄을 불러왔어요 (단어 {words}개, 출처 {source})": {
        "en": "Imported {lines} lyric lines ({words} words, source: {source})",
        "ja": "歌詞 {lines} 行を読み込みました（単語 {words} 個、ソース {source}）",
        "zh-Hans": "已导入 {lines} 行歌词（{words} 个词，来源：{source}）",
    },
    "가사를 넣을 곡을 먼저 열어 주세요.": {
        "en": "Open a song first before importing lyrics.",
        "ja": "歌詞を読み込む前に曲を開いてください。",
        "zh-Hans": "请先打开歌曲再导入歌词。",
    },
    "가사 파일을 하나만 골라 주세요: {path}": {
        "en": "Choose a single lyrics file: {path}",
        "ja": "歌詞ファイルを 1 つだけ選んでください: {path}",
        "zh-Hans": "请只选择一个歌词文件：{path}",
    },
    "가사 JSON을 건너뛰었어요(형식 오류): {name}": {
        "en": "Skipped lyrics JSON (invalid format): {name}",
        "ja": "歌詞 JSON をスキップしました（形式エラー）: {name}",
        "zh-Hans": "已跳过歌词 JSON（格式无效）：{name}",
    },
    "SRT 가사를 건너뛰었어요(형식 오류): {name}": {
        "en": "Skipped SRT lyrics (invalid format): {name}",
        "ja": "SRT 歌詞をスキップしました（形式エラー）: {name}",
        "zh-Hans": "已跳过 SRT 歌词（格式无效）：{name}",
    },
    "같은 폴더의 project.json을 함께 읽었어요: {name}": {
        "en": "Also read sibling project.json: {name}",
        "ja": "同じフォルダの project.json も読み込みました: {name}",
        "zh-Hans": "已同时读取同目录下的 project.json：{name}",
    },
    "같은 폴더의 lyrics.json을 함께 읽었어요: {name}": {
        "en": "Also read sibling lyrics.json: {name}",
        "ja": "同じフォルダの lyrics.json も読み込みました: {name}",
        "zh-Hans": "已同时读取同目录下的 lyrics.json：{name}",
    },
    "같은 폴더의 가사 시간이 오디오 길이와 맞지 않아 건너뛰었어요.": {
        "en": "Skipped sibling lyrics because their timing doesn't match the audio length.",
        "ja": "同じフォルダの歌詞は長さが音声と一致しないためスキップしました。",
        "zh-Hans": "同目录下的歌词时长与音频不匹配，已跳过。",
    },
    "프로젝트 파일 안의 JSON이 너무 커요: {name}": {
        "en": "A JSON file inside the project archive is too large: {name}",
        "ja": "プロジェクトファイル内の JSON が大きすぎます: {name}",
        "zh-Hans": "项目文件内的 JSON 过大：{name}",
    },
    "프로젝트 파일 안의 JSON을 읽지 못했어요: {name}": {
        "en": "Couldn't read a JSON file inside the project archive: {name}",
        "ja": "プロジェクトファイル内の JSON を読み込めませんでした: {name}",
        "zh-Hans": "无法读取项目文件内的 JSON：{name}",
    },
    "프로젝트 파일을 읽지 못했어요: {path}": {
        "en": "Couldn't read the project file: {path}",
        "ja": "プロジェクトファイルを読み込めませんでした: {path}",
        "zh-Hans": "无法读取项目文件：{path}",
    },
    "프로젝트 폴더 안에는 프로젝트 파일을 저장할 수 없어요: {path}": {
        "en": "Can't save a project archive inside its own project folder: {path}",
        "ja": "プロジェクトフォルダの中にはプロジェクトファイルを保存できません: {path}",
        "zh-Hans": "无法将项目文件保存在其自身的项目文件夹内：{path}",
    },
    "프로젝트 파일을 저장했어요: {name} ({n}개 파일)": {
        "en": "Saved project file: {name} ({n} files)",
        "ja": "プロジェクトファイルを保存しました: {name}（{n} ファイル）",
        "zh-Hans": "已保存项目文件：{name}（{n} 个文件）",
    },
    "암호화된 ZIP 파일은 가져올 수 없어요: {path}": {
        "en": "Can't import an encrypted ZIP file: {path}",
        "ja": "暗号化された ZIP ファイルは読み込めません: {path}",
        "zh-Hans": "无法导入加密的 ZIP 文件：{path}",
    },
    "AfterTake 프로젝트 파일(.aftertake)이 아니에요: {path}": {
        "en": "Not an AfterTake project file (.aftertake): {path}",
        "ja": "AfterTake プロジェクトファイル（.aftertake）ではありません: {path}",
        "zh-Hans": "不是有效的 AfterTake 项目文件（.aftertake）：{path}",
    },
    "지원하지 않는 프로젝트 파일 버전이에요: {path}": {
        "en": "Unsupported project file version: {path}",
        "ja": "対応していないプロジェクトファイルのバージョンです: {path}",
        "zh-Hans": "不支持的项目文件版本：{path}",
    },
    "프로젝트 파일의 종류가 일치하지 않아요: {path}": {
        "en": "Project archive kind doesn't match project.json: {path}",
        "ja": "プロジェクトファイルの種類が一致しません: {path}",
        "zh-Hans": "项目文件类型与 project.json 不匹配：{path}",
    },
    "AfterTake 프로젝트 파일(.aftertake)에 beat.json이 없어요: {path}": {
        "en": "The .aftertake project file is missing beat.json: {path}",
        "ja": ".aftertake プロジェクトファイルに beat.json がありません: {path}",
        "zh-Hans": ".aftertake 项目文件缺少 beat.json：{path}",
    },
    "프로젝트 파일에 원곡 오디오가 없어요: {path}": {
        "en": "The project archive is missing its main audio file: {path}",
        "ja": "プロジェクトファイルに原曲オーディオがありません: {path}",
        "zh-Hans": "项目文件缺少原曲音频：{path}",
    },
    "프로젝트 파일에 허용되지 않은 항목이 있어요: {name}": {
        "en": "The project archive contains a disallowed entry: {name}",
        "ja": "プロジェクトファイルに許可されていない項目が含まれています: {name}",
        "zh-Hans": "项目文件包含不允许的条目：{name}",
    },
    "기존 프로젝트와 종류가 달라 덮어쓸 수 없어요: {path}": {
        "en": "Can't overwrite an existing project of a different kind: {path}",
        "ja": "既存のプロジェクトと種類が異なるため上書きできません: {path}",
        "zh-Hans": "无法覆盖不同类型的现有项目：{path}",
    },
    "프로젝트 파일을 가져왔어요: {title} ({n}개 파일)": {
        "en": "Imported project file: {title} ({n} files)",
        "ja": "プロジェクトファイルを読み込みました: {title}（{n} ファイル）",
        "zh-Hans": "已导入项目文件：{title}（{n} 个文件）",
    },
    "AfterTake 프로젝트 파일(.aftertake)의 beat.json 형식이 올바르지 않아요: {path}": {
        "en": "The .aftertake project file has an invalid beat.json format: {path}",
        "ja": ".aftertake プロジェクトファイルの beat.json 形式が正しくありません: {path}",
        "zh-Hans": ".aftertake 项目文件中的 beat.json 格式无效：{path}",
    },
    "프로젝트 폴더를 읽지 못했어요: {path}": {
        "en": "Couldn't read project folder: {path}",
        "ja": "プロジェクトフォルダを読み込めませんでした: {path}",
        "zh-Hans": "无法读取项目文件夹：{path}",
    },
    "내보내는 동안 프로젝트 파일이 바뀌었어요. 작업이 끝난 뒤 다시 시도해 주세요.": {
        "en": "Project files changed while exporting. Please try again once other tasks finish.",
        "ja": "書き出し中にプロジェクトファイルが変更されました。他の作業が終わってからもう一度お試しください。",
        "zh-Hans": "导出期间项目文件发生了变化。请在其他任务完成后重试。",
    },
    "이미 있는 프로젝트예요: {path} (새 이름으로 가져오려면 --slug를 지정하세요. 기존 프로젝트를 통째로 교체하려면 import-project --replace-existing을 쓰세요; 기존 마커·수정본·녹음이 모두 덮어써져요)": {
        "en": "The project already exists: {path} (use --slug to import under a new name; use import-project --replace-existing to replace the whole project, overwriting all existing markers, fixes, and recordings)",
        "ja": "プロジェクトはすでにあります: {path}（別の名前で取り込むには --slug を指定してください。既存プロジェクトを丸ごと置き換えるには import-project --replace-existing を使ってください。既存のマーク・修正版・録音はすべて上書きされます）",
        "zh-Hans": "项目已存在：{path}（要以新名称导入请指定 --slug；要完全替换现有项目请使用 import-project --replace-existing，这会覆盖所有现有标记、修复版和录音）",
    },
    "이전 백업 정리를 다시 시도했지만 보류됐어요({backup}): {error}": {
        "en": "Retrying cleanup of the previous backup was deferred ({backup}): {error}",
        "ja": "以前のバックアップの整理を再試行しましたが保留されました（{backup}）: {error}",
        "zh-Hans": "重试清理旧备份时已延后（{backup}）：{error}",
    },
    "이전 프로젝트 교체 복구에 실패했어요. 원본 백업은 {backup}에 남아 있어요: {error}": {
        "en": "Couldn't recover the previous project replacement. The original backup remains at {backup}: {error}",
        "ja": "以前のプロジェクト置き換えの復旧に失敗しました。元のバックアップは {backup} に残っています: {error}",
        "zh-Hans": "无法恢复之前的项目替换。原始备份仍保留在 {backup}：{error}",
    },
    "프로젝트 교체와 원복이 모두 실패했어요. 원래 프로젝트 백업은 {backup}에 남아 있어요: {error}": {
        "en": "Both replacing the project and restoring the original failed. The original backup remains at {backup}: {error}",
        "ja": "プロジェクトの置き換えと復元の両方に失敗しました。元のバックアップは {backup} に残っています: {error}",
        "zh-Hans": "替换项目和恢复原项目均失败。原始备份仍保留在 {backup}：{error}",
    },
    "프로젝트를 교체하지 못해 원래 프로젝트를 되돌렸어요: {path} ({error})": {
        "en": "Couldn't replace the project, so the original project was restored: {path} ({error})",
        "ja": "プロジェクトを置き換えられなかったため、元のプロジェクトを復元しました: {path}（{error}）",
        "zh-Hans": "无法替换项目，已恢复原项目：{path}（{error}）",
    },
    "프로젝트를 가져왔지만 이전 백업 정리가 보류됐어요({backup}). 다음 가져오기 때 다시 정리해요.": {
        "en": "Imported the project, but cleanup of the previous backup was deferred ({backup}). It will be retried on the next import.",
        "ja": "プロジェクトを取り込みましたが、以前のバックアップの整理は保留されました（{backup}）。次回の取り込み時に再試行します。",
        "zh-Hans": "已导入项目，但旧备份的清理已延后（{backup}），下次导入时将重试清理。",
    },
    "프로젝트를 게시하지 못했어요: {path} ({error})": {
        "en": "Couldn't publish the project: {path} ({error})",
        "ja": "プロジェクトを配置できませんでした: {path}（{error}）",
        "zh-Hans": "无法发布项目：{path}（{error}）",
    },
    "LRC 가사를 건너뛰었어요(형식 오류): {name}": {
        "en": "Skipped LRC lyrics (invalid format): {name}",
        "ja": "LRC 歌詞をスキップしました（形式エラー）: {name}",
        "zh-Hans": "已跳过 LRC 歌词（格式无效）：{name}",
    },
    "Markdown 앞머리(---) 형식이 올바르지 않아요: {path}": {
        "en": "Invalid Markdown front matter (---): {path}",
        "ja": "Markdown のフロントマター（---）の形式が正しくありません: {path}",
        "zh-Hans": "Markdown 前置元数据（---）格式无效：{path}",
    },
    "이전 프로젝트 교체 기록을 읽을 수 없어요({path}). 안전을 위해 가져오기를 멈췄어요.": {
        "en": "Couldn't read the previous project replacement record ({path}). Stopped importing for safety.",
        "ja": "以前のプロジェクト置き換え記録を読み取れません（{path}）。安全のため取り込みを中止しました。",
        "zh-Hans": "无法读取之前的项目替换记录（{path}）。为安全起见已停止导入。",
    },
    "이전 백업({backup})이 아직 정리되지 않아 같은 이름의 프로젝트 작업을 진행할 수 없어요: {error}": {
        "en": "Can't proceed on this project name while the previous backup ({backup}) hasn't been cleaned up: {error}",
        "ja": "以前のバックアップ（{backup}）がまだ整理されていないため、同じ名前のプロジェクト操作を進められません: {error}",
        "zh-Hans": "旧备份（{backup}）尚未清理完成，无法继续操作同名项目：{error}",
    },
    "이전 프로젝트 교체가 완전히 끝나지 않았어요. 원본 백업({backup})과 교체 기록({journal})을 확인해 주세요.": {
        "en": "The previous project replacement didn't finish cleanly. Check the original backup ({backup}) and replacement record ({journal}).",
        "ja": "以前のプロジェクト置き換えが完了していません。元のバックアップ（{backup}）と置き換え記録（{journal}）を確認してください。",
        "zh-Hans": "之前的项目替换未完全完成。请检查原始备份（{backup}）和替换记录（{journal}）。",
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
