import SwiftUI

struct ShortcutsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private struct Item { let key: String; let title: String; let detail: String }

    private var sections: [(String, [Item])] {
        [
            (String(localized: "재생과 탐색"), [
                Item(key: "Space", title: String(localized: "재생 / 일시정지"), detail: String(localized: "지금 커서 위치에서 듣거나 멈춰요")),
                Item(key: "Home", title: String(localized: "처음으로"), detail: String(localized: "곡의 맨 앞(0:00)으로 이동해요")),
                Item(key: "L", title: String(localized: "구간 반복"), detail: String(localized: "고른 구간이나 열린 마커를 계속 반복해 들어요")),
                Item(key: "[ / ]", title: String(localized: "속도 조절"), detail: String(localized: "음높이는 그대로 두고 느리게 또는 원래 속도로 들어요")),
                Item(key: "F / + / −", title: String(localized: "타임라인 확대·축소"), detail: String(localized: "전체 보기(F)와 확대(+)/축소(−)")),
            ]),
            (String(localized: "마커 찍고 비교하기"), [
                Item(key: "M", title: String(localized: "마커 추가"), detail: String(localized: "드래그한 구간이나 커서 위치에 새 마커를 만들어요")),
                Item(key: "`", title: String(localized: "원본 ↔ 수정본 비교"), detail: String(localized: "원본과 수정본(또는 완성본)을 즉시 바꿔 들어요")),
                Item(key: "0 / 1–9", title: String(localized: "바로 골라 듣기"), detail: String(localized: "0은 원본, 1–9는 열린 마커의 수정본 번호를 바로 재생해요")),
                Item(key: "R", title: String(localized: "바뀐 소리만 듣기"), detail: String(localized: "수정본에서 빠지거나 바뀐 부분의 차이만 들어요")),
                Item(key: "B", title: String(localized: "선택한 주파수 대역만 듣기"), detail: String(localized: "스펙트로그램에서 고른 주파수 대역만 남기고 들어요")),
                Item(key: "⌘0", title: String(localized: "정밀 보기 열기/닫기"), detail: String(localized: "곡 전체 파형 아래에 확대 파형·비교 줄·스펙트로그램을 열거나 닫아요")),
                Item(key: "⌘1", title: String(localized: "수정본 줄 접기/펼치기"), detail: String(localized: "열린 마커의 수정본을 모두 보거나, 비교하는 것 하나만 남겨요")),
                Item(key: "⌘2", title: String(localized: "스펙트로그램 켜기/끄기"), detail: String(localized: "주파수 그림을 열어 대역을 드래그할 수 있어요")),
                Item(key: "⌘3", title: String(localized: "음표 줄 접기/펼치기"), detail: String(localized: "악기의 음표를 피아노 롤로 보거나 한 줄로 접어요")),
                Item(key: "⌘4", title: String(localized: "스템 줄 접기/펼치기"), detail: String(localized: "악기별 줄을 보거나 한 줄로 접어요. 접어도 솔로와 뮤트는 그대로예요")),
            ]),
            (String(localized: "정리와 저장"), [
                Item(key: "↑ / ↓", title: String(localized: "이전·다음 마커"), detail: String(localized: "마커 목록을 순서대로 옮겨 다녀요")),
                Item(key: "← / →", title: String(localized: "마커 위치 미세 이동"), detail: String(localized: "선택한 마커 위치를 조금씩 앞뒤로 옮겨요")),
                Item(key: "⌘Z", title: String(localized: "되돌리기"), detail: String(localized: "마커 삭제·이동·유형·이펙트·점검 제외 등을 되돌려요")),
                Item(key: "Esc", title: String(localized: "닫기 / 선택 해제"), detail: String(localized: "메모 입력 끝내기, 열린 마커 닫기, 선택 지우기")),
                Item(key: "⌘S", title: String(localized: "고친 곡 저장…"), detail: String(localized: "형식과 폴더를 골라 완성본을 저장해요")),
                Item(key: "⌘/", title: String(localized: "단축키 창 열기"), detail: String(localized: "언제든 이 단축키 안내를 다시 열어요")),
            ]),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("단축키 안내")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(OutlineButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(sections, id: \.0) { title, items in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                            Card {
                                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                                    if idx > 0 { RowDivider() }
                                    HStack(spacing: 12) {
                                        Text(verbatim: item.key)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Color(Theme.ink))
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .frame(minWidth: 74)
                                            .studioTile(on: false, radius: 6)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.title)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .foregroundStyle(Color(Theme.ink))
                                            Text(item.detail)
                                                .font(.system(size: 11))
                                                .foregroundStyle(Color(Theme.sub))
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                }
                            }
                        }
                    }
                }
            }
            .frame(height: 440)
        }
        .padding(20)
        .frame(width: 520)
        .background(Color(Theme.bg))
    }
}
