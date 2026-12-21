"""Text only the Windows app shows: key (Korean) -> (en, ja, zh-Hans).

The words the two apps share live in app/Localizable.xcstrings (through app/translations.py) and are read
from there by scripts/export-winui-strings.py; nothing of that is repeated here. Add an entry here only for
a string that has no place in the Mac app (a Windows-only setting, an installer message).

Same rules as app/translations.py: keep the key's placeholders (%@, %lld, %.1f, ...), use positional ones
(%1$@, %2$@) when a language needs another order, and write the same text four times for a symbol or a name
that is the same in every language. A key that is already in the catalogue is refused.
"""

T: "dict[str, tuple[str, str, str]]" = {
    # Live Windows language changes and the PowerShell setup flow.
    "시스템 언어 따르기": ("Follow system language", "システム言語に合わせる", "跟随系统语言"),
    "시작 화면의 지구본 메뉴에서 언제든 언어를 바꿀 수 있어요.": (
        "You can change the language anytime from the globe menu on the start screen.",
        "スタート画面の地球アイコンからいつでも言語を変更できます。",
        "可随时通过开始界面的地球图标切换语言。",
    ),
    "1. PowerShell에 위 명령을 한 번 붙여넣어 등록하세요.": (
        "1. Paste the command above into PowerShell once to register AfterTake.",
        "1. 上のコマンドを PowerShell に一度貼り付けて登録します。",
        "1. 将上述命令粘贴到 PowerShell 中执行一次，完成注册。",
    ),
    "이전 연결 기록": ("Previously connected", "接続履歴あり", "曾经连接"),
    "다시 실행": ("Redo", "やり直す", "重做"),
    "완성본 듣기": ("Listen to master", "完成版を聴く", "试听成品"),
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
    "완성본 저장…": (
        "Save finished song…",
        "完成版を保存…",
        "保存成品…",
    ),
    "폴더 열기": (
        "Open folder",
        "フォルダを開く",
        "打开文件夹",
    ),
    "이 곡의 완성본을 만들까요?": (
        "Create the finished version of this song?",
        "この曲の完成版を作成しますか？",
        "要生成这首歌的成品吗？",
    ),
    "취소하고 다시 만들기": (
        "Cancel and rebuild fixes",
        "キャンセルして作り直す",
        "取消并重新生成",
    ),
    "이 비트에는 Windows에서 재생할 수 없는 오디오 클립이나 Audio Unit이 있어요. 모든 소리를 포함하려면 Mac에서 WAV나 곡으로 내보내세요.": (
        "This beat has audio clips or Audio Units that Windows cannot play. Export the WAV or song on a Mac to include all sounds.",
        "このビートにはWindowsで再生できないオーディオクリップまたはAudio Unitがあります。すべての音を含めるにはMacでWAVまたは曲に書き出してください。",
        "此节拍含有 Windows 无法播放的音频片段或 Audio Unit。请在 Mac 上导出 WAV 或歌曲以保留所有声音。",
    ),
    "오디오 출력 장치를 확인한 뒤 다시 재생해 주세요.": (
        "Check your audio output device and press Play again.",
        "音声出力デバイスを確認して、もう一度再生してください。",
        "请检查音频输出设备，然后重新播放。",
    ),
    "가져온 프로젝트 폴더를 찾지 못했어요. 곡 목록에서 다시 열어 주세요.": (
        "Couldn’t find the imported project folder. Reopen it from the library.",
        "読み込んだプロジェクトのフォルダが見つかりません。曲一覧から開き直してください。",
        "找不到导入的项目文件夹。请从曲库重新打开。",
    ),
    "작업이 끝났어요": (
        "Task complete",
        "処理が完了しました",
        "任务已完成",
    ),
    "작업을 취소했어요": (
        "Task canceled",
        "処理をキャンセルしました",
        "任务已取消",
    ),
    "작업을 마치지 못했어요. 입력 파일을 확인한 뒤 다시 시도해 주세요.": (
        "Couldn’t complete the task. Check the input file and try again.",
        "処理を完了できませんでした。入力ファイルを確認して再試行してください。",
        "无法完成任务。请检查输入文件后重试。",
    ),
    "처리 시간이 초과됐어요. 다시 시도해 주세요.": (
        "Processing timed out. Try again.",
        "処理がタイムアウトしました。再試行してください。",
        "处理超时。请重试。",
    ),
    "엔진을 시작하지 못했어요. ZIP 파일 전체를 다시 풀어 주세요.": (
        "Couldn’t start the engine. Extract the entire ZIP again.",
        "エンジンを起動できませんでした。ZIP全体をもう一度展開してください。",
        "无法启动引擎。请重新解压整个 ZIP 文件。",
    ),
    "파일 위치와 쓰기 권한, 남은 저장 공간을 확인해 주세요.": (
        "Check the file location, write permissions, and available disk space.",
        "ファイルの場所、書き込み権限、空き容量を確認してください。",
        "请检查文件位置、写入权限和可用空间。",
    ),
    "프로젝트를 읽지 못했어요. 파일과 앱 버전을 확인해 주세요.": (
        "Couldn’t read the project. Check the files and app version.",
        "プロジェクトを読み込めません。ファイルとアプリのバージョンを確認してください。",
        "无法读取项目。请检查文件和应用版本。",
    ),
    "곡을 먼저 열어 주세요.": (
        "Open a song first.",
        "先に曲を開いてください。",
        "请先打开歌曲。",
    ),
    "AfterTake를 시작하지 못했어요. ZIP 파일 전체를 다시 풀어 주세요.": (
        "AfterTake couldn’t start. Extract the entire ZIP again.",
        "AfterTakeを起動できませんでした。ZIP全体をもう一度展開してください。",
        "AfterTake 无法启动。请重新解压整个 ZIP 文件。",
    ),
    "라이선스 문서를 찾지 못했어요. ZIP 파일 전체를 다시 풀어 주세요.": (
        "Licence document missing. Extract the entire ZIP again.",
        "ライセンス文書がありません。ZIP全体をもう一度展開してください。",
        "未找到许可文件。请重新解压整个 ZIP 文件。",
    ),
    "Windows 번들에는 swift-f0 음정 분석용 ONNX 모델(약 135 KB, MIT)이 포함돼요. 스템 분리 모델은 해당 기능을 처음 사용할 때 별도로 내려받아요.": (
        "The Windows bundle includes the swift-f0 ONNX pitch model (about 135 KB, MIT). Stem separation models download separately on first use.",
        "Windows版には音程解析用のswift-f0 ONNXモデル（約135 KB、MIT）が含まれます。ステム分離モデルは初回使用時に別途ダウンロードされます。",
        "Windows 版内置 swift-f0 ONNX 音高分析模型（约 135 KB，MIT）。分轨模型在首次使用时另行下载。",
    ),
    "이 Windows 버전에는 AI 모델 가중치가 포함되지 않아요. 음높이는 내장 YIN 알고리즘으로 분석하고, 스템 분리 모델은 처음 사용할 때 내려받아요.": (
        "This Windows build includes no AI model weights. Pitch analysis uses the built-in YIN algorithm. Stem separation models download on first use.",
        "この Windows 版には AI モデルの重みは含まれていません。音高の解析には内蔵の YIN アルゴリズムを使用し、ステム分離モデルは初回使用時にダウンロードします。",
        "此 Windows 版本不包含 AI 模型权重。音高分析使用内置的 YIN 算法，分轨模型在首次使用时下载。",
    ),
    "최신 버전을 사용 중이에요": (
        "You’re up to date",
        "最新バージョンを使っています",
        "已是最新版本",
    ),
    "현재 버전: %@": (
        "Current version: %@",
        "現在のバージョン: %@",
        "当前版本：%@",
    ),
    "새 버전 %1$@을(를) 사용할 수 있어요 (현재 %2$@)": (
        "Version %1$@ is available (you have %2$@)",
        "新しいバージョン %1$@ が利用できます（現在 %2$@）",
        "发现新版本 %1$@（当前 %2$@）",
    ),
    "업데이트를 확인하는 중…": (
        "Checking for updates…",
        "アップデートを確認中…",
        "正在检查更新…",
    ),
    "업데이트를 확인하지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도하거나 릴리스 페이지를 열어 주세요.": (
        "Couldn’t check for updates. Check your internet connection and try again, or open the releases page.",
        "アップデートを確認できませんでした。ネット接続を確認して再試行するか、リリースページを開いてください。",
        "无法检查更新。请检查网络连接后重试，或打开发布页面。",
    ),
    "다운로드 페이지 열기": (
        "Open download page",
        "ダウンロードページを開く",
        "打开下载页面",
    ),
    "지금 다시 확인": (
        "Check again",
        "もう一度確認",
        "重新检查",
    ),
    "SHA-256: %@": (
        "SHA-256: %@",
        "SHA-256: %@",
        "SHA-256: %@",
    ),
    "이 알림 닫기": (
        "Dismiss",
        "閉じる",
        "关闭提醒",
    ),
    "하루에 한 번 GitHub 릴리스 정보만 확인하며, PC 정보는 보내지 않아요.": (
        "Checks GitHub Releases once a day and sends no system profile.",
        "1日に1回 GitHub リリース情報のみを確認し、PC 情報は送信しません。",
        "每天仅检查一次 GitHub 发布信息，不发送任何设备信息。",
    ),
}
