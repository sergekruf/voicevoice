import Foundation

/// Адреса сайтов и почты, продиктованные словами: «Ozon точка ру слэш селлер» →
/// «ozon.ru/seller», «инфо собака токаревлаб точка ру» → «info@tokarevlab.ru».
/// Движки (GigaAM v4 в том числе) пишут такие адреса словами, как слышат.
///
/// Срабатывает только при известной доменной зоне в конце: «слово точка ру/ком/рф…».
/// Поэтому «ключевая точка роста» и «точка, нет» не трогаются. Кириллические части
/// пишутся латиницей: сначала по списку известных имён (озон → ozon, гмейл → gmail),
/// иначе по транслитерации (селлер → seller). Для зоны «рф» кириллица остаётся.
enum SpokenAddress {
    /// Зона → как писать. Кириллические варианты — так их пишет движок.
    private static let zones: [String: String] = [
        "ру": "ru", "ru": "ru", "ком": "com", "com": "com", "рф": "рф",
        "орг": "org", "org": "org", "net": "net", "io": "io", "ио": "io",
        "су": "su", "su": "su", "dev": "dev", "ai": "ai", "pro": "pro",
        "инфо": "info", "info": "info", "me": "me", "app": "app",
        "tech": "tech", "shop": "shop", "store": "store", "site": "site",
        "online": "online", "онлайн": "online", "бай": "by", "by": "by",
        "кз": "kz", "kz": "kz", "уа": "ua", "ua": "ua",
    ]

    /// Известные имена, которые транслитерация написала бы не так.
    private static let knownNames: [String: String] = [
        "гмейл": "gmail", "джимейл": "gmail", "жимейл": "gmail", "гмайл": "gmail",
        "яндекс": "yandex", "мейл": "mail", "майл": "mail", "почта": "pochta",
        "озон": "ozon", "вайлдберриз": "wildberries", "вайлдберис": "wildberries",
        "гитхаб": "github", "гугл": "google", "ютуб": "youtube", "телеграм": "telegram",
        "вконтакте": "vk", "вк": "vk", "битрикс": "bitrix", "авито": "avito",
        "селлер": "seller", "инфо": "info", "админ": "admin", "суппорт": "support",
        "вектролаб": "vectrolab", "векторлаб": "vectrolab", "векторалаб": "vectrolab", "вектор-лаб": "vectrolab",
        "токаревлаб": "tokarevlab",
    ]

    private static let translit: [Character: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh",
        "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o",
        "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f", "х": "h", "ц": "ts",
        "ч": "ch", "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu",
        "я": "ya",
    ]

    /// Слово адреса; дефис внутри допустим — движок пишет «вектор-лаб» одним словом.
    private static let w = #"[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)*"#
    private static let localSep = #"\s+(?:точка|дефис|тире|нижнее\s+подчёркивание|нижнее\s+подчеркивание|подчёркивание|подчеркивание)\s+"#
    private static let domainSep = #"\s+(?:точка|дефис|тире)\s+"#
    private static let pathSep = #"\s+(?:слэш|слеш|slash)\s+"#

    /// [локальная часть (+ группы цифр) + «собака»]? (метка разделитель)+ зона (слэш сегмент)*.
    /// Первая метка может быть из нескольких латинских слов — движок дробит имя:
    /// «voice voice точка ру» → voicevoice.ru. Кириллические слова перед адресом не берутся.
    private static let regex: NSRegularExpression? = {
        let zoneAlt = zones.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        let pattern = "(?<![\\p{L}\\p{N}@./-])"
            + "(?:(\(w)(?:\(localSep)\(w))*(?:[\\s,]+\\d+)*),?\\s+собака\\s+)?"
            + "((?:(?:[a-z]+\\s+)+[a-z0-9]+|\(w))\(domainSep)(?:\(w)\(domainSep))*(?:\(zoneAlt)))(?![\\p{L}\\p{N}])"
            + "((?:\(pathSep)\(w))*)"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    static func assemble(_ text: String) -> String {
        guard let re = regex, text.range(of: "точка", options: .caseInsensitive) != nil else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += render(ns, m)
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    private static func render(_ ns: NSString, _ m: NSTextCheckingResult) -> String {
        let part = { (i: Int) -> String? in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        // Домен: «метка точка метка дефис метка зона».
        let domainWords = split(part(2) ?? "")
        guard let zoneWord = domainWords.last?.lowercased(), let zone = zones[zoneWord] else {
            return ns.substring(with: m.range)
        }
        let cyrillicZone = zone == "рф"
        var domain = ""
        for token in domainWords.dropLast() { domain += convert(token, keepCyrillic: cyrillicZone) }
        domain += zone

        var result = ""
        if let local = part(1) {
            // «Сергей, 20 26, собака…» — движок ставит запятые по паузам; цифры — часть имени.
            result = split(local.replacingOccurrences(of: ",", with: " "))
                .map { convert($0, keepCyrillic: false) }.joined() + "@"
        }
        result += domain
        if let path = part(3), !path.isEmpty {
            for token in split(path) { result += convert(token, keepCyrillic: cyrillicZone) }
        }
        return result
    }

    /// Разбивает на слова и разделители, разделители уже в виде «.», «-», «_», «/».
    private static func split(_ s: String) -> [String] {
        var t = s.lowercased()
        for (spoken, sign) in [("нижнее подчёркивание", " _ "), ("нижнее подчеркивание", " _ "),
                               ("подчёркивание", " _ "), ("подчеркивание", " _ ")] {
            t = t.replacingOccurrences(of: spoken, with: sign)
        }
        return t.split(whereSeparator: \.isWhitespace).map { word in
            switch word {
            case "точка": return "."
            case "дефис", "тире": return "-"
            case "слэш", "слеш", "slash": return "/"
            default: return String(word)
            }
        }
    }

    private static func convert(_ token: String, keepCyrillic: Bool) -> String {
        if [".", "-", "_", "/"].contains(token) || keepCyrillic { return token }
        if let known = knownNames[token] { return known }
        return token.map { translit[$0] ?? String($0) }.joined()
    }
}
