// ShortcutsDialog.cs: 단축키 안내, the keys of the song workbench (the Mac's ShortcutsSheet.swift, with the keys
// this keyboard has).

using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

internal static class ShortcutsDialog
{
    public static Task ShowAsync(IWorkbench host)
    {
        (string Title, (string Key, string Name, string Detail)[] Items)[] groups =
        [
            ("재생과 탐색",
            [
                ("Space", "재생 / 일시정지", "지금 커서 위치에서 듣거나 멈춰요"),
                ("Home", "처음으로", "곡의 맨 앞(0:00)으로 이동해요"),
                ("L", "구간 반복", "고른 구간이나 열린 마커를 계속 반복해 들어요"),
                ("[ / ]", "속도 조절", "음높이는 그대로 두고 느리게 또는 원래 속도로 들어요"),
                ("F / + / −", "타임라인 확대·축소", "전체 보기(F)와 확대(+)/축소(−)"),
                ("Ctrl+[", "가사 0.01초 당기기", ""),
                ("Ctrl+]", "가사 0.01초 밀기", ""),
                ("Ctrl+Shift+[", "가사 0.1초 당기기", ""),
                ("Ctrl+Shift+]", "가사 0.1초 밀기", ""),
            ]),
            ("마커 찍고 비교하기",
            [
                ("M", "마커 추가", "드래그한 구간이나 커서 위치에 새 마커를 만들어요"),
                ("`", "원본 ↔ 수정본 비교", "원본과 수정본(또는 완성본)을 즉시 바꿔 들어요"),
                ("0 / 1–9", "바로 골라 듣기", "0은 원본, 1–9는 열린 마커의 수정본 번호를 바로 재생해요"),
                ("R", "바뀐 소리만 듣기", "수정본에서 빠지거나 바뀐 부분의 차이만 들어요"),
                ("B", "선택한 주파수 대역만 듣기", "스펙트로그램에서 고른 주파수 대역만 남기고 들어요"),
                ("Ctrl+0", "정밀 보기 열기/닫기", "곡 전체 파형 아래에 확대 파형·비교 줄·스펙트로그램을 열거나 닫아요"),
                ("Ctrl+1", "수정본 줄 접기/펼치기", "열린 마커의 수정본을 모두 보거나, 비교하는 것 하나만 남겨요"),
                ("Ctrl+2", "스펙트로그램 켜기/끄기", "정밀 보기에서 주파수 그림을 함께 보여줘요. (⌘2)"),
                ("Ctrl+3", "음표 줄 접기/펼치기", "악기의 음표를 피아노 롤로 보거나 한 줄로 접어요"),
                ("Ctrl+4", "스템 줄 접기/펼치기", "악기별 줄을 보거나 한 줄로 접어요. 접어도 솔로와 뮤트는 그대로예요"),
            ]),
            ("정리와 저장",
            [
                ("Alt+← / →", "이전·다음 마커", "마커 목록을 순서대로 옮겨 다녀요"),
                ("Ctrl+Z", "되돌리기", "마커 삭제·이동·유형·이펙트·점검 제외 등을 되돌려요"),
                ("Esc", "닫기 / 선택 해제", "메모 입력 끝내기, 열린 마커 닫기, 선택 지우기"),
                ("Ctrl+S", "고친 곡 저장…", "형식과 폴더를 골라 완성본을 저장해요"),
                ("Ctrl+I", "노래 파일·ZIP·폴더 가져오기…", ""),
                ("Ctrl+N", "새 비트…", ""),
                ("Ctrl+O", "프로젝트 열기…", ""),
            ]),
        ];
        var body = Column(16);
        body.Width = 480;
        foreach (var (title, items) in groups)
        {
            var rows = Column(9);
            foreach (var (key, name, detail) in items)
            {
                var cap = Label(key, 12, true);
                cap.FontFamily = new FontFamily("Consolas");
                cap.TextWrapping = TextWrapping.NoWrap;
                FrameworkElement desc = string.IsNullOrEmpty(detail)
                    ? Label(T(name), 13, true)
                    : Column(1, Label(T(name), 13, true), Label(Ui.Keys(T(detail)), 12, color: "AfterTakeSubBrush"));
                rows.Children.Add(Across(12, (cap, 108), (desc, -1)));
            }
            body.Children.Add(Column(7, Label(T(title), 13, true, "AfterTakeSubBrush"), StudioCard(rows, 14)));
        }
        return host.ShowDialogAsync(new ContentDialog
        {
            Title = T("단축키 안내"),
            Content = new ScrollViewer { Content = body, MaxHeight = 520 },
            CloseButtonText = T("닫기"),
        });
    }
}
