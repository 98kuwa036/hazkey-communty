import Foundation

/// 見分けにくい単独記号への説明 (注釈) の対応表
///
/// azooKey-Desktop PR #371 の対応表の移植 (自前移植版Hazkeyへ移植済みのものと同じ表)
///
/// 候補テキスト全体が表の記号と完全一致する場合のみ注釈を付け、候補の表記と順序は変えない
enum SymbolAnnotation {

    /// 候補テキストに対応する記号名を返す (表に無い場合はnil)
    static func text(for candidateText: String) -> String? {
        switch candidateText {
        case "-":  // U+002D HYPHEN-MINUS
            return "半角ハイフン"
        case "－":  // U+FF0D FULLWIDTH HYPHEN-MINUS
            return "全角ハイフン"
        case "ｰ":  // U+FF70 HALFWIDTH KATAKANA LETTER SMALL TU (長音符形)
            return "半角長音符"
        case "ー":  // U+30FC KATAKANA-HIRAGANA PROLONGED SOUND MARK
            return "全角長音符"
        case "−":  // U+2212 MINUS SIGN
            return "マイナス記号"
        default:
            return nil
        }
    }
}
