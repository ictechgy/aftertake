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
    # The Mac folds the lanes of fixes at their header alone; here the bar over the timeline has a button for it too.
    "수정본 펼치기": ("Unfold the fixes", "修正版を開く", "展开修复版"),
    "수정본 접기": ("Fold the fixes", "修正版をたたむ", "收起修复版"),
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
    "설치 후 다시 시작": ("Install and restart", "インストールして再起動", "安装并重启"),
    "설치 파일을 확인한 뒤 AfterTake를 닫고 업데이트해요.": (
        "AfterTake will verify the installer, then close to install the update.",
        "インストーラーを検証してから AfterTake を閉じて更新します。",
        "验证安装程序后，AfterTake 将关闭并安装更新。",
    ),
    "포터블 버전은 다운로드 페이지에서 직접 업데이트해 주세요.": (
        "You’re using the portable version. Update it manually from the download page.",
        "ポータブル版はダウンロードページから手動で更新してください。",
        "你正在使用便携版，请前往下载页面手动更新。",
    ),
    "이 버전의 서명을 확인할 수 없어 다운로드 페이지에서만 업데이트할 수 있어요.": (
        "AfterTake can’t verify the signature for this version. Update from the download page.",
        "このバージョンの署名を確認できません。ダウンロードページから更新してください。",
        "无法验证此版本的签名，请前往下载页面更新。",
    ),
    "업데이트 다운로드 중…": ("Downloading update…", "アップデートをダウンロード中…", "正在下载更新…"),
    "설치 파일과 서명을 확인하는 중…": (
        "Verifying installer and signature…", "インストーラーと署名を検証中…", "正在验证安装程序和签名…",
    ),
    "다운로드 또는 서명 확인에 실패해 설치를 중단했어요.": (
        "The download or signature check failed. Nothing was installed.",
        "ダウンロードまたは署名の検証に失敗したため、インストールを中止しました。",
        "下载或签名验证失败，已停止安装。",
    ),
    "진행 중인 작업이 끝나면 다시 업데이트해 주세요.": (
        "Try updating again when the current task finishes.",
        "現在の処理が終わってからもう一度更新してください。",
        "请等待当前任务完成后再更新。",
    ),
    "다른 AfterTake 창을 닫고 다시 업데이트해 주세요.": (
        "Close the other AfterTake window and try updating again.",
        "ほかの AfterTake ウィンドウを閉じて、もう一度更新してください。",
        "请关闭其他 AfterTake 窗口后重试更新。",
    ),
    "AfterTake에 연결된 AI 도구를 종료한 뒤 다시 업데이트해 주세요.": (
        "Quit the AI tool connected to AfterTake and try updating again.",
        "AfterTake に接続している AI ツールを終了して、もう一度更新してください。",
        "请退出连接到 AfterTake 的 AI 工具后重试更新。",
    ),
    "설치 승인을 기다리는 중…": (
        "Waiting for installation approval…",
        "インストールの承認を待っています…",
        "正在等待安装授权…",
    ),
    "설치 승인을 기다리는 시간이 지났어요. 업데이트를 다시 시도해 주세요.": (
        "The installation approval timed out. Try updating again.",
        "インストールの承認がタイムアウトしました。もう一度更新してください。",
        "等待安装授权超时，请重试更新。",
    ),
    "설치가 취소되었거나 시작되지 않았어요. 업데이트를 다시 시도해 주세요.": (
        "Installation was cancelled or couldn’t start. Try updating again.",
        "インストールがキャンセルされたか、開始できませんでした。もう一度更新してください。",
        "安装已取消或无法启动，请重试更新。",
    ),
    "업데이트를 완료하지 못해 AfterTake를 다시 열었어요. 다시 시도해 주세요.": (
        "AfterTake reopened because the update didn’t finish. Try updating again.",
        "更新を完了できなかったため、AfterTake を再起動しました。もう一度更新してください。",
        "更新未完成，已重新打开 AfterTake。请重试更新。",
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
    # Closing, opening and taking files in: what the window says when it cannot go on.
    "프로젝트를 닫지 못했어요": ("Could not close the project", "プロジェクトを閉じられませんでした", "无法关闭项目"),
    "저장하지 않고 닫기": ("Close without saving", "保存せずに閉じる", "不保存并关闭"),
    "한 번에 하나만 열 수 있어요": ("Only one project can be opened at a time", "一度に開けるのは1つだけです", "一次只能打开一个项目"),
    "프로젝트 폴더는 다른 파일 없이 하나만 골라 주세요.": (
        "Choose one project folder on its own, with no other files.",
        "プロジェクトフォルダーは、ほかのファイルなしで1つだけ選んでください。",
        "请只选择一个项目文件夹，不要同时选择其他文件。",
    ),
    "한 번에 한 곡만 가져올 수 있어요": ("Only one song can be imported at a time", "一度に取り込めるのは1曲だけです", "一次只能导入一首歌"),
    "ZIP이나 곡 폴더는 하나씩 골라 주세요.": (
        "Choose one ZIP or song folder at a time.",
        "ZIPや曲フォルダーは1つずつ選んでください。",
        "请逐个选择 ZIP 或歌曲文件夹。",
    ),
    "전체 곡 파일이 여러 개예요. 한 곡의 전체 곡과 스템만 함께 골라 주세요.": (
        "There is more than one full mix. Choose the full mix and the stems of a single song.",
        "全体の曲ファイルが複数あります。1曲分の全体の曲とステムだけを選んでください。",
        "包含多个完整混音文件。请只选择同一首歌的完整混音和分轨。",
    ),
    "곡 폴더 고르기…": ("Choose song folder…", "曲フォルダーを選ぶ…", "选择歌曲文件夹…"),
    "언어를 바꿨어요. 엔진이 쓰는 일부 문구는 곡 목록으로 돌아가면 새 언어로 바뀌어요.": (
        "Language changed. Some text written by the engine switches after you return to the song list.",
        "言語を変更しました。エンジンが書く一部の文言は、曲リストに戻ると新しい言語になります。",
        "语言已更改。引擎写入的部分文字会在返回歌曲列表后切换为新语言。",
    ),
    # Putting the stems from before back: the two sets side by side.
    "지금 스템": ("Current stems", "今のステム", "当前分轨"),
    "되돌릴 스템": ("Stems to restore", "元に戻すステム", "要还原的分轨"),
    # The guides: what the Windows screen has where the Mac has stem lanes.
    "아래에서 확대 파형·비교 줄·스펙트로그램을 다뤄요. 같은 자리 ‘정밀 닫기(⌘0)’를 누르면 작업은 유지한 채 곡 전체 화면으로 접혀요.": (
        "Work with the zoomed waveform, the comparison lane and the spectrogram below. Click ‘Hide detail (⌘0)’ in the same spot to fold back while keeping all work.",
        "下で拡大波形・比較レーン・スペクトログラムを扱えます。同じ場所の「詳細を閉じる (⌘0)」を押すと、作業を残したまま曲全体に戻ります。",
        "在下方操作放大波形、对比轨和频谱图。点击同一位置的“收起详细 (⌘0)”即可在保留工作的情况下回到整首视图。",
    ),
    "보컬과 악기를 나눠 두었어요": ("Vocals and instruments are split", "ボーカルと楽器を分けておきました", "人声和乐器已经分离"),
    "나눈 스템은 마커의 ‘직접 수정’에서 음정을 고치거나 직접 다시 부를 때 쓰여요. ‘스템 분리’ 메뉴에서 다른 모델로 다시 나누거나 외부 스템을 가져올 수 있어요.": (
        "The stems are used under a marker’s ‘Manual’, to correct a note or record your own vocals. In the ‘Split stems’ menu you can split again with another model or import external stems.",
        "分けたステムは、マーカーの「手動で修正」で音程を直したり自分で歌い直したりするときに使います。「ステム分離」メニューから別のモデルで分け直したり、外部ステムを取り込んだりできます。",
        "分好的分轨用于标记的“手动修复”，可校正音高或亲自重唱。在“分轨分离”菜单中可以换模型重新分离，或导入外部分轨。",
    ),
    "처음 한 번만 모델을 받아 이 PC에서 나눠요": (
        "Downloads the model once, then splits on this PC",
        "最初に一度だけモデルを取得し、このPCで分離します",
        "仅首次下载模型，之后在这台电脑上分离",
    ),
    "처음 분리할 때 AI 모델(약 13~480 MB)을 한 번 내려받고, 다음부터는 저장된 모델로 바로 나눠요. 진행 상황은 창 아래에 나오고, 끝나면 ‘스템 분리’ 옆에 어떤 스템인지 표시돼요.": (
        "The first split downloads an AI model (about 13–480 MB) once; after that it splits with the saved model right away. Progress shows at the bottom of the window, and when it is done the kind of stems is shown next to ‘Split stems’.",
        "最初の分離時にAIモデル（約13〜480 MB）を一度ダウンロードし、次回からは保存済みのモデルですぐに分離します。進み具合はウィンドウの下に表示され、完了すると「ステム分離」の横にどのステムかが表示されます。",
        "首次分离时会下载一次 AI 模型（约 13–480 MB），之后直接使用已保存的模型分离。进度显示在窗口底部，完成后“分轨分离”旁会显示分轨类型。",
    ),
    "가로로 끌면 시간 구간, 위아래로 네모 박스를 끌면 삐 소리·치찰음 같은 특정 주파수 대역만 콕 집어 마킹해요. 대역이 필요 없으면 위쪽 파형에서 끌어도 돼요.": (
        "Drag horizontally for a time range, or drag a box up and down to mark only a specific frequency band like a whistle or harsh sibilance. If you do not need a band, drag on the waveform above.",
        "横にドラッグすれば時間範囲、上下に四角く囲めばピー音や歯擦音などの特定周波数帯だけを指定できます。帯域が不要なら上の波形をドラッグしても構いません。",
        "横向拖动选择时间区间，上下框选则可锁定啸叫或齿音等特定频段。不需要频段时，在上方波形上拖动即可。",
    ),
    "곡 전체·확대 파형·스펙트로그램 어디든 거슬리는 구간을 마우스로 끌면 마커가 만들어져요. 스펙트로그램에서는 위아래로 네모 박스를 끌어 특정 주파수 대역만 콕 집을 수도 있어요.": (
        "Drag across rough spots anywhere—full song, zoomed waveform or spectrogram—to add a marker. On the spectrogram, drag a box up and down to pinpoint a specific frequency band.",
        "曲全体・拡大波形・スペクトログラムのどこでも気になる箇所をドラッグするとマーカーを作れます。スペクトログラムでは上下に四角く囲って特定の周波数帯だけを指定できます。",
        "在整首歌、放大波形或频谱图的任意位置拖动有问题的片段即可添加标记。在频谱图上还可以上下框选，精准锁定特定频段。",
    ),
    # 직접 다시 부르기: the recording window.
    "WAV 테이크 가져오기…": ("Import WAV take…", "WAVテイクを取り込む…", "导入 WAV 录音…"),
    "목소리만 듣기": ("Voice only", "声だけ聴く", "只听人声"),
    "녹음 중… 마커 끝까지 불러 주세요": ("Recording… sing to the end of the marker", "録音中… マーカーの終わりまで歌ってください", "正在录音… 请唱到标记结束"),
    "미리듣기 재생 중…": ("Playing the preview…", "プレビューを再生中…", "正在播放预览…"),
    "녹음하거나 WAV 테이크를 가져오세요": ("Record, or import a WAV take", "録音するか、WAVテイクを取り込んでください", "请录音或导入 WAV 录音"),
    "녹음 시간이 한도에 닿아 멈췄어요. 여기까지는 테이크로 남겼어요.": (
        "Recording stopped at the time limit. What was recorded is kept as a take.",
        "録音時間の上限に達したため停止しました。ここまではテイクとして残しました。",
        "已达到录音时长上限并停止。已录部分保留为录音片段。",
    ),
    "지금 스템은 상업 이용 조건이 확인되지 않았어요. 발매 전에 이용 조건을 확인하세요.": (
        "The commercial-use terms of these stems are not confirmed. Check them before you release.",
        "このステムは商用利用の条件が確認されていません。リリース前に利用条件を確認してください。",
        "当前分轨的商业使用条件尚未确认。发行前请核实使用条件。",
    ),
    "연구용 가중치로 나눈 스템으로는 직접 다시 부르기를 쓸 수 없어요.": (
        "Record Your Own Vocals cannot use stems split with research weights.",
        "研究用の重みで分けたステムでは「自分で歌い直す」を使えません。",
        "使用研究权重分离的分轨无法用于“亲自重唱”。",
    ),
    "녹음을 시작하지 못했어요. 마이크가 연결돼 있는지, Windows 설정의 ‘개인 정보 및 보안’에서 데스크톱 앱의 마이크 사용을 허용했는지 확인해 주세요.": (
        "Could not start recording. Check that a microphone is connected and that Windows Settings > Privacy & security lets desktop apps use the microphone.",
        "録音を開始できませんでした。マイクが接続されているか、Windowsの設定の「プライバシーとセキュリティ」でデスクトップアプリのマイク使用が許可されているか確認してください。",
        "无法开始录音。请检查麦克风是否已连接，并在 Windows 设置的“隐私和安全性”中允许桌面应用使用麦克风。",
    ),
    # Stem split, stem import and external tools.
    "체크포인트 · 라이선스 고지": ("Checkpoint and license notice", "チェックポイント・ライセンスのお知らせ", "检查点与许可说明"),
    "Kim + SCNet-large 하이브리드는 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있어요. 제3자 저장소(Hugging Face, 약 509 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.": (
        "Kim + SCNet-large hybrid uses MIT weights whose authors disclosed non-commercial/research datasets (MUSDB18, MoisesDB, MUSDB18-HQ) in training. Weights download from Hugging Face (~509 MB) at your choice, and you are responsible for verifying commercial legality.",
        "Kim + SCNet-large ハイブリッドは MIT の重みですが、学習データに研究・非商用音源（MUSDB18・MoisesDB・MUSDB18-HQ）が含まれます。重みは Hugging Face（約 509 MB）からユーザーの選択で取得され、商用利用の適法性確認は利用者の責任となります。",
        "Kim + SCNet-large 混合方案采用 MIT 权重，但训练数据包含研究/非商业音频（MUSDB18、MoisesDB、MUSDB18-HQ）。权重由您选择从 Hugging Face（约 509 MB）下载，商业使用合法性由您自行核实。",
    ),
    "안내를 확인했고, 결과물의 이용 조건은 제가 확인할게요": (
        "I have read this and will check the terms for using the result myself",
        "案内を確認しました。結果の利用条件は自分で確認します",
        "我已阅读说明，并会自行确认成果的使用条件",
    ),
    "처음 한 번만 내려받아요 (약 %lld MB). 저장 위치: %@": (
        "Downloaded once (about %lld MB). Saved in: %@",
        "ダウンロードは最初の一度だけです（約 %lld MB）。保存先: %@",
        "仅首次下载（约 %lld MB）。保存位置：%@",
    ),
    "파일 고르기…": ("Choose file…", "ファイルを選ぶ…", "选择文件…"),
    "제한 시간 (초, %lld~%lld)": ("Time limit (seconds, %lld–%lld)", "制限時間（秒、%lld〜%lld）", "超时时间（秒，%lld–%lld）"),
    "셸 없이 인자를 그대로 넘겨 실행해요. 외부 도구와 모델의 라이선스는 직접 확인해 주세요.": (
        "Runs without a shell, passing the arguments as they are. Check the licenses of the external tool and its model yourself.",
        "シェルを使わず、引数をそのまま渡して実行します。外部ツールとモデルのライセンスはご自身で確認してください。",
        "不经过 Shell，直接按原样传递参数运行。请自行确认外部工具及其模型的许可。",
    ),
    "원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘외부 스템 가져오기’) 사용을 권장합니다.": (
        "You are responsible for verifying copyrights on your songs, stems, lyrics, and MIDI, complying with third-party AI service terms and downloaded model weight terms, and confirming lawful commercial release. For commercial releases, we recommend importing lossless WAV stems created in your DAW or a licensed commercial stem tool (‘Import external stems’).",
        "原曲・ステム・歌詞・MIDIの著作権、外部AIサービスの利用規約、ダウンロードしたモデル重みの条件遵守、および成果物の商用利用における適法性の確認責任はユーザーにあります。商用リリースにはDAWや商用ステムツールで書き出したロスレスWAVの取り込み（「外部ステムを取り込む」）をおすすめします。",
        "用户需自行确认原曲、分轨、歌词及 MIDI 的版权，遵守第三方 AI 服务条款与所下载模型权重的使用条件，并确保作品商业发行的合法性。用于商业发行时，建议通过 DAW 或已获商业授权的工具导入无损 WAV 分轨（“导入外部分轨”）。",
    ),
    # The beat workbench.
    "곡으로 내보내기": ("Export to Song", "曲として書き出す", "导出为歌曲"),
    "이 마디는 고른 클립 밖이에요. 클립은 %lld–%lld마디에 있어요.": (
        "This bar is outside the chosen clip, which covers bars %lld–%lld.",
        "この小節は選んだクリップの外です。クリップは%lld–%lld小節にあります。",
        "此小节不在所选片段内。片段位于第 %lld–%lld 小节。",
    ),
    "클립으로 가기": ("Go to the clip", "クリップへ移動", "前往片段"),
    "빈 칸을 누르면 음표를 넣고, 음표의 첫 칸을 누르면 지워요. 이어진 칸을 누르면 음표를 골라요.": (
        "Click an empty cell to add a note and a note’s first cell to delete it. Click the rest of a note to select it.",
        "空いたマスを押すと音符を入れ、音符の最初のマスを押すと消えます。続きのマスを押すと音符を選びます。",
        "点击空格添加音符，点击音符的首格将其删除。点击音符的其余部分可选中它。",
    ),
    # Retired from the Mac right-panel polish (시안 A) while Windows WinUI still references them.
    "AI가 확인했어요": ("Seen by AI", "AIが確認済み", "AI 已查看"),
    "AI에게 맡기기": ("Leave it to AI", "AIに任せる", "交给 AI"),
    "거슬리는 소리 종류를 고르면 수정본이 자동으로 만들어져요. 원본과 수정본을 번갈아 들어 본 뒤, 아래에서 ‘이걸로 선택’ 또는 ‘원본 유지’를 누르세요.": (
        "Pick the sound issue and a fix is generated automatically. Switch between original and fix to compare, then click 'Choose this' or 'Keep original' below.",
        "気になる音の種類を選ぶと修正版を自動作成します。原音と修正版を聞き比べてから、下で「これを選ぶ」または「オリジナルのまま」を押してください。",
        "选择令人介意的声音类型即可自动生成修复版。交替试听原音和修复版后，在下方点击“选这个”或“保留原版”。",
    ),
    "무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)": (
        "What bothers you (it names the marker and goes with the AI request)",
        "何が気になるか（マーカーの名前になり、AIへの依頼にも入ります）",
        "哪里不舒服（会成为标记名称，也会写进 AI 请求）",
    ),
    "알맞게": ("Medium", "ほどよく", "适中"),
    "어떤 소리가 거슬리나요?": ("What sound bothers you?", "どんな音が気になりますか？", "哪种声音刺耳？"),
    "요청 목록에 있어요": ("On the request list", "依頼リストにあります", "在请求列表中"),
    "직접 수정": ("Manual", "手動で修正", "手动修复"),
    # Retired from Mac Round 2 right-panel & stems popover polish while Windows WinUI still references them.
    "다시 부르기": ("Sing Again", "歌い直す", "重唱"),
    "외부 스템 가져오기…": ("Import external stems…", "外部ステムを読み込む…", "导入外部分轨…"),
    # Retired from Mac Round 3 TopBarMorePopover while Windows WinUI still references it.
    "대기": ("Idle", "待機", "待机"),
    # Retired from Mac Round 4 StageControlBar, StemsSection, and StemsQuickPopover while Windows WinUI still references them.
    "분리 옵션": ("Split options", "分離オプション", "分离选项"),
    "정밀 닫기": ("Hide detail", "詳細を閉じる", "收起详细"),
    "‘정밀 보기(⌘0)’로 확대 파형·비교 줄·스펙트로그램을 열고, ‘정밀 닫기’를 눌러도 작업은 그대로 남으며 같은 버튼으로 언제든 되돌아와요. 옆 ‘스템 분리’로 보컬·악기를 나눠요.": (
        "Open zoom, comparison lanes and spectrogram with 'Detail view (⌘0)'. Closing keeps all your work intact—click the same button anytime to bring it back. Use 'Split stems' beside it for vocals and instruments.",
        "「詳細ビュー (⌘0)」で拡大波形・比較レーン・スペクトログラムを開けます。「詳細を閉じる」を押しても作業はそのまま残り、同じボタンでいつでも戻れます。隣の「ステム分離」でボーカルと楽器を分けられます。",
        "用“详细视图 (⌘0)”展开放大波形、对比轨和频谱图。收起后所有操作都会保留，随时点同一个按钮即可恢复。旁的“分离分轨”用于拆分人声和乐器。",
    ),
    "파일 가져오기…": ("Import files…", "ファイルを取り込む…", "导入文件…"),
    # Windows v0.2.0 UI parity: Windows-specific release notes, PC cache wording, and quick stems popover heading.
    "이 PC에서 나누기": ("Split on this PC", "このPCで分離", "在此电脑上分离"),
    "이 PC 캐시 폴더에 이미 준비되어 있어요": (
        "Already cached on this PC",
        "このPCのキャッシュフォルダーに準備済みです",
        "已缓存在此电脑中",
    ),
    "모델이 이미 이 PC에 캐시되어 바로 시작해요": (
        "The model is already cached on this PC and starts right away",
        "モデルはこのPCにキャッシュ済みのため、すぐに開始します",
        "模型已缓存在此电脑上，可立即开始",
    ),
    "마커 편집과 스템 분리 진행 안내를 더 직관적으로 다듬고, 외부 러너 이어받기와 오류 안내를 보강했어요.": (
        "Streamlined marker editing and stem separation progress, with resumable external runner downloads and clearer errors.",
        "マーカー編集とステム分離の進捗表示をより分かりやすく整え、外部ランナーのレジューム対応とエラー案内を強化しました。",
        "优化了标记编辑与分轨进度提示，并增强了外部工具断点续传与错误说明。",
    ),
    "목록 ‘편집’으로 여러 마커를 한 번에 지우거나 Ctrl+Z로 복구하고, 스펙트로그램에서 네모 영역을 고르면 ‘이 영역 마커 만들기’ 바가 바로 떠요.": (
        "Use Edit in the marker list to delete multiple markers at once or restore with Ctrl+Z, and drag a box on the spectrogram to reveal the Create Marker bar.",
        "一覧の「編集」で複数マーカーを一括削除したり Ctrl+Z で復元でき、スペクトログラム上で範囲を囲むと「この範囲でマーカー作成」バーが表示されます。",
        "在标记列表点击“编辑”可批量删除标记或用 Ctrl+Z 恢复，在频谱图框选区域后会直接显示“为此区域创建标记”工具条。",
    ),
    "곡 점검 상태를 화면 가운데 카드로 또렷하게 보여 주고, 상단 ‘스템 분리’ 메뉴에서 보컬·4스템과 파일 가져오기를 바로 실행해요.": (
        "Shows song checkup status in a centered card and lets you launch vocal/4-stem splits and imports straight from the top Stems menu.",
        "曲チェックの状態を画面中央のカードで見やすく表示し、上部の「ステム分離」メニューからボーカル・4ステム分離や読み込みをすぐ実行できます。",
        "在画面中央卡片中清晰展示歌曲检查状态，并可通过顶部“分轨分离”菜单直接发起人声/四分轨分离与导入。",
    ),
    "실시간 스템 진행률 · 외부 러너 이어받기": (
        "Live stem progress & resumable runner downloads",
        "リアルタイム進捗表示と外部ランナーのレジューム対応",
        "实时分轨进度与外部工具断点续传",
    ),
    "분리 진행률·오류 안내와 대용량 외부 러너 자동 이어받기를 지원하며, DirectML GPU 가속을 기본 내장해요.": (
        "Supports live progress, clearer errors, and automatic HTTP Range resume for large external runners, with DirectML GPU acceleration built in.",
        "進捗・分かりやすいエラー案内・大容量外部ランナーの自動レジュームに対応し、DirectML GPU 高速化を標準内蔵しています。",
        "支持实时进度、清晰的错误提示与大型外部工具自动断点续传，并默认内置 DirectML GPU 加速。",
    ),
    "CPU 모드": (
        "CPU mode",
        "CPU モード",
        "CPU 模式",
    ),
    "확대 구간 좌우 이동": (
        "Pan zoomed timeline",
        "拡大範囲を左右に移動",
        "左右平移缩放区域",
    ),
    "라이트, 다크, 또는 Windows 시스템 설정을 따라가요.": (
        "Follows Light, Dark, or your Windows appearance setting.",
        "ライト、ダーク、または Windows の外観設定に従います。",
        "遵循浅色、深色或 Windows 系统外观设置。",
    ),
    "마커에서 고른 수정 %lld곳을 원곡과 자연스럽게 합친 뒤 새 파일로 저장해요. 원본 오디오는 바뀌지 않아요.": (
        "Blends the %lld chosen marker fix(es) naturally with the song and saves a new file. Your original audio stays unchanged.",
        "マーカーで選んだ修正 %lld か所を原曲と自然になじませて新しいファイルに保存します。元のオーディオは変わりません。",
        "将标记中选择的 %lld 处修复与原曲自然融合并保存为新文件。原始音频不会被修改。",
    ),
    "원곡에 아래 전체 다듬기와 음량을 적용해 새 파일로 저장해요. 원본 오디오는 바뀌지 않아요.": (
        "Applies the whole-song polish and loudness settings below and saves a new file. Your original audio stays unchanged.",
        "原曲に下の全体仕上げと音量を適用して新しいファイルに保存します。元のオーディオは変わりません。",
        "将下方的整曲润色与响度设置应用到原曲并保存为新文件。原始音频不会被修改。",
    ),
    "마커 목록이 바뀌어서 삭제를 취소했어요. 다시 확인해 주세요.": (
        "Deletion was cancelled because the marker list changed. Please check again.",
        "マーカー一覧が変更されたため削除を中止しました。もう一度確認してください。",
        "标记列表已发生变化，已取消删除。请重新确认。",
    ),
    "마스터 설정이 바뀌어 저장을 취소했어요. 설정을 확인한 뒤 다시 저장해 주세요.": (
        "Saving was cancelled because the master settings changed. Review the settings and try again.",
        "マスター設定が変更されたため保存を中止しました。設定を確認してもう一度保存してください。",
        "母带设置已发生变化，已取消保存。请确认设置后重试。",
    ),
    "외부 스템 러너 목록을 읽지 못했어요. ‘12스템 외부 러너…’에서 설정을 확인해 주세요.": (
        "Couldn't read the external stem runner list. Check its settings in ‘12-stem external runner…’.",
        "外部ステムランナー一覧を読み込めませんでした。「12ステム外部ランナー…」で設定を確認してください。",
        "无法读取外部运行器列表。请在“12 轨外部运行器…”中检查设置。",
    ),
    "외부 스템 러너 설정 파일(stem_runners.json)을 읽지 못했어요. 손상된 파일은 백업해 두고 새 목록으로 시작하거나 폴더를 열어 직접 확인해 주세요.": (
        "Couldn't read the external stem runner settings file (stem_runners.json). Back up the damaged file to start fresh, or open the folder to inspect it.",
        "外部ステムランナー設定ファイル（stem_runners.json）を読み込めませんでした。破損したファイルをバックアップして新規作成するか、フォルダーを開いて確認してください。",
        "无法读取外部运行器配置文件（stem_runners.json）。请备份损坏的文件后重新开始，或打开文件夹直接查看。",
    ),
    "백업 후 초기화": (
        "Back up and reset",
        "バックアップして初期化",
        "备份并重置",
    ),
    "다시 읽기": (
        "Reload",
        "再読み込み",
        "重新加载",
    ),
    "손상된 설정 파일을 백업하고 새 목록을 준비했어요: %@": (
        "Backed up the damaged settings file and prepared a fresh list: %@",
        "破損した設定ファイルをバックアップして新しい一覧を準備しました: %@",
        "已备份损坏的配置文件并准备好新列表: %@",
    ),
    "JSON 형식이 손상되어 외부 스템 러너 목록을 읽지 못했어요.": (
        "Couldn't read the external stem runner list because the JSON format is corrupted.",
        "JSON 形式が破損しているため、外部ステムランナー一覧を読み込めませんでした。",
        "由于 JSON 格式损坏，无法读取外部运行器列表。",
    ),
    "더 새 버전의 앱에서 만든 외부 스템 러너 설정 파일이에요. 앱을 업데이트한 뒤 다시 열어 주세요.": (
        "This external stem runner settings file was created by a newer version of the app. Update the app and try again.",
        "新しいバージョンのアプリで作成された外部ステムランナー設定ファイルです。アプリを更新してからもう一度開いてください。",
        "此外部运行器配置文件由更新版本的应用创建。请更新应用后重试。",
    ),
    "외부 스템 러너 설정 항목이 올바르지 않아 목록을 읽지 못했어요.": (
        "Couldn't read the external stem runner list because one or more entries are invalid.",
        "外部ステムランナー設定の項目が不正なため、一覧を読み込めませんでした。",
        "由于外部运行器配置项无效，无法读取列表。",
    ),
    "외부 스템 러너 설정 파일이 이미 복구되어 현재 목록을 불러왔어요.": (
        "The external stem runner settings file was already repaired, so the current list has been loaded.",
        "外部ステムランナー設定ファイルはすでに修復されていたため、現在の一覧を読み込みました。",
        "外部运行器配置文件已修复，已加载当前列表。",
    ),
    "스템 분리 전 모델·용량·라이선스를 요약 카드로 정리하고, 고친 곡 저장 대화상자와 정밀 보기 전환 시 흔들림을 깔끔하게 다듬었어요.": (
        "Summarizes stem model, size, and license before splitting, refreshes the Save Song dialog, and stabilizes the Detail view toggle.",
        "分離前のモデル・容量・ライセンスを要約カードに整理し、保存ダイアログと詳細ビュー切り替え時の揺れを整えました。",
        "在分轨前用摘要卡片展示模型、大小与许可，优化保存歌曲弹窗并消除切换详细视图时的抖动。",
    ),
    "보컬·4스템 로컬 분리, 외부 무손실 스템 가져오기, Claude Code·Codex 등 AI 도구 연동을 지원해요.": (
        "Supports local vocal and 4-stem separation, lossless external stem import, and AI tool integration with Claude Code and Codex.",
        "ローカルのボーカル・4ステム分離、外部ロスレスステム読み込み、Claude Code・Codex などの AI ツール連携に対応しています。",
        "支持本地人声与四分轨分离、无损外部分轨导入，以及 Claude Code 和 Codex 等 AI 工具联动。",
    ),
    "선택한 수정본이 바뀌어 저장을 취소했어요. 목록을 확인한 뒤 다시 저장해 주세요.": (
        "Canceled saving because the selected fixes changed. Review the list and try saving again.",
        "選択した修正版が変更されたため保存をキャンセルしました。一覧を確認してもう一度保存してください。",
        "由于所选修复版已更改，已取消保存。请确认列表后重试。",
    ),
    # External stem runners dialog (Mac-style recommended cards + advanced editor).
    "추천 러너": (
        "Recommended",
        "おすすめ",
        "推荐运行器",
    ),
    "직접 설정…": (
        "Configure…",
        "手動設定…",
        "手动配置…",
    ),
    "등록됨": (
        "Registered",
        "登録済み",
        "已注册",
    ),
    "미등록": (
        "Not registered",
        "未登録",
        "未注册",
    ),
    "직접 등록한 러너": (
        "Custom runners",
        "手動登録したランナー",
        "自定义运行器",
    ),
    "리테이크·음정 편집 미지원 · 상업 발매 불가": (
        "No retake or pitch editing · Non-commercial only",
        "リテイク・音程編集非対応 · 商用リリース不可",
        "不支持重唱与音高编辑 · 仅限非商业用途",
    ),
    "모델별 가중치 라이선스 개별 확인": (
        "Check each model’s weight license separately",
        "モデルごとに重みのライセンスを個別確認",
        "请逐一确认各模型的权重许可",
    ),
    "추가 분리 도구를 골라 실행하거나 직접 등록해 실행해요.": (
        "Pick an external separation tool or register your own CLI to run it.",
        "追加の分離ツールを選んで実行するか、直接登録して実行できます。",
        "选择外部分离工具或自行注册 CLI 后运行。",
    ),
    "공식 출처에서 격리 폴더(%@)에 설치되며 언제든 제거할 수 있어요.": (
        "Installs from official sources into an isolated folder (%@) and can be removed anytime.",
        "公式ソースから隔離フォルダ（%@）にインストールされ、いつでも削除できます。",
        "会从官方源安装到隔离文件夹（%@），可随时卸载。",
    ),
    "이 PC에서 찾은 %1$@를 등록해요. 코드 라이선스는 %2$@이지만 모델 가중치(%3$@)는 연구·비상업 목적 전용이라 상업 발매곡에 쓸 수 없고, 결과 스템은 항상 연구용으로 표시돼요.": (
        "Registers %1$@ found on this PC. The code license is %2$@, but the model weights (%3$@) are for research and non-commercial use only, cannot be used in commercial releases, and resulting stems are always marked as research-only.",
        "この PC で見つかった %1$@ を登録します。コードライセンスは %2$@ ですが、モデル重み（%3$@）は研究・非商用目的専用のため商用リリースには使用できず、生成されたステムは常に研究用として表示されます。",
        "将注册在此 PC 上找到的 %1$@。代码许可为 %2$@，但模型权重（%3$@）仅限研究和非商业用途，不可用于商业发行，生成的分轨将始终标记为仅限研究。",
    ),
    "외부 러너를 제거하는 중…": (
        "Removing external runner…",
        "外部ランナーを削除中…",
        "正在卸载外部运行器…",
    ),
    "남은 설치 파일을 정리하는 중…": (
        "Cleaning up leftover install files…",
        "残りのインストールファイルを整理中…",
        "正在清理残留安装文件…",
    ),
    "약 %@ GB": (
        "About %@ GB",
        "約 %@ GB",
        "约 %@ GB",
    ),
    "줄어드는 마디에서 시작하는 MIDI 클립에 음표가 있어 마디 수를 줄일 수 없어요. 피아노 롤에서 해당 클립의 음표를 모두 지운 뒤 다시 줄여 주세요(빈 클립은 함께 정리돼요).": (
        "Can’t shorten this section because MIDI clips starting in the bars being removed still have notes. Clear all notes from those clips in the piano roll and try again (empty clips are removed automatically).",
        "短くすると消える小節から始まる MIDI クリップにノートがあるため小節数を減らせません。ピアノロールでそのクリップのノートをすべて消してからもう一度お試しください（空のクリップは自動で整理されます）。",
        "要缩短的小节中开始的 MIDI 片段仍包含音符，无法减少小节数。请在钢琴卷帘中清除这些片段的全部音符后重试（空片段会自动清理）。",
    ),
    "NVIDIA GPU가 감지되었어요. 재설치하면 CUDA 가속을 쓸 수 있어요.": (
        "NVIDIA GPU detected. Reinstall to enable CUDA acceleration.",
        "NVIDIA GPU が検出されました。再インストールすると CUDA 高速化を利用できます。",
        "检测到 NVIDIA GPU。重新安装即可启用 CUDA 加速。",
    ),
    "NVIDIA GPU(%@)가 감지되었어요. 재설치하면 CUDA 가속을 쓸 수 있어요.": (
        "NVIDIA GPU (%@) detected. Reinstall to enable CUDA acceleration.",
        "NVIDIA GPU（%@）が検出されました。再インストールすると CUDA 高速化を利用できます。",
        "检测到 NVIDIA GPU（%@）。重新安装即可启用 CUDA 加速。",
    ),
    "CUDA 재설치…": (
        "Reinstall with CUDA…",
        "CUDA で再インストール…",
        "使用 CUDA 重新安装…",
    ),
    "가사를 불러왔어요": (
        "Imported lyrics",
        "歌詞を読み込みました",
        "已导入歌词",
    ),
    "다른 창이나 도구에서 마커를 바꿨어요. 충돌을 해결한 뒤 다시 저장해 주세요.": (
        "Markers changed in another window or tool. Resolve the conflict and try saving again.",
        "別のウィンドウやツールでマーカーが変更されました。競合を解消してからもう一度保存してください。",
        "其他窗口或工具已更改标记。请解决冲突后再试保存。",
    ),
    "완성본 피크 진단, 단독 가사·.aftertake 프로젝트 파일, Windows CUDA 스템 가속과 편집 기능을 보강했어요.": (
        "Enhances finished-song peak diagnostics, standalone lyrics and .aftertake project archives, plus Windows CUDA stem acceleration and editing.",
        "完成版のピーク診断、単独歌詞・.aftertake プロジェクトファイル、Windows CUDA ステム高速化と編集機能を強化しました。",
        "增强了成品峰值诊断、独立歌词与 .aftertake 项目文件，以及 Windows CUDA 分轨加速与编辑功能。",
    ),
    "NVIDIA CUDA 외부 스템 가속 & 타임라인·비트 편집 보강": (
        "NVIDIA CUDA external stem acceleration & timeline/beat editing",
        "NVIDIA CUDA 外部ステム高速化 & タイムライン・ビート編集強化",
        "NVIDIA CUDA 外部分轨加速与时间线/节拍编辑增强",
    ),
    "NVIDIA GPU를 감지해 CUDA 가속으로 외부 스템 러너를 설치·전환할 수 있고, 가사 오프셋 조절, 박자 분석, 마커 드래그, 비트 구간 편집을 지원해요.": (
        "Detects NVIDIA GPUs to install or switch external stem runners with CUDA acceleration, and adds lyrics offset nudging, beat analysis, marker dragging, and beat section editing.",
        "NVIDIA GPU を検出して CUDA 高速化で外部ステムランナーを導入・切り替えでき、歌詞オフセット調整、拍子解析、マーカードラッグ、ビート区間編集に対応しました。",
        "自动检测 NVIDIA GPU 并以 CUDA 加速安装或切换外部分轨运行器，同时支持歌词偏移微调、节拍分析、标记拖动和节拍段落编辑。",
    ),
    "가져오기·스템 복구 안정성 개선": (
        "Safer import rollback & stem recovery",
        "読み込みロールバックとステム復元の安定性改善",
        "导入回滚与分轨恢复稳定性提升",
    ),
    "가져오기 실패 시 이전 프로젝트 상태를 안전하게 되돌리고, 스템 백업 복구 안정성을 강화했어요.": (
        "Safely restores the previous project state when an import fails, and hardens stem backup recovery.",
        "読み込み失敗時に以前のプロジェクト状態を安全に元へ戻し、ステムバックアップ復元の安定性を強化しました。",
        "在导入失败时安全还原之前的项目状态，并加强了分轨备份恢复的可靠性。",
    ),
}
