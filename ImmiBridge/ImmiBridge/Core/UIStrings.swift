import Foundation

/// Display-only localization. Persisted safety reasons and protocol messages are
/// deliberately unchanged: language selection must never alter safety decisions.
public enum UIStrings {
    public static func locale(for choice: String) -> Locale {
        if choice == "en" {return Locale(identifier:"en")}
        if choice == "zh-Hans" {return Locale(identifier:"zh-Hans")}
        return Locale(identifier:Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "zh-Hans":"en")
    }
    public static var currentLocale: Locale {locale(for:UserDefaults.standard.string(forKey:"interfaceLanguage") ?? "system")}
    private static var resources: Bundle {
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }
    private static func table(_ language: String) -> [String:String] {
        guard let path = resources.path(forResource:"Localizable",ofType:"strings",inDirectory:nil,forLocalization:language),
              let data = try? Data(contentsOf:URL(fileURLWithPath:path)),
              let table = try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:String] else {return [:]}
        return table
    }
    private static let english = table("en")
    private static let chinese = table("zh-Hans")
    private static let token = try! NSRegularExpression(pattern:#"%(?:(\d+)\$)?[-+#0 ]*\d*(?:\.\d+)?(?:hh|ll|l|z)?[@difuoxXgG]"#)
    private struct Pattern {
        let prefix: String
        let regex: NSRegularExpression
        let positions: [Int]
        let translated: String
    }
    private static let patterns: [Pattern] = english.compactMap {key,value in
        let text = key as NSString
        let tokens = token.matches(in:key,range:NSRange(location:0,length:text.length))
        guard !tokens.isEmpty, key.range(of:#"\p{Han}"#,options:.regularExpression) != nil else {return nil}
        var cursor = 0;var regex = "^";var positions: [Int] = []
        for (index,item) in tokens.enumerated() {
            regex += NSRegularExpression.escapedPattern(for:text.substring(with:NSRange(location:cursor,length:item.range.location-cursor)).replacingOccurrences(of:"%%",with:"%")) + "(.*?)"
            positions.append(item.range(at:1).location == NSNotFound ? index + 1:Int(text.substring(with:item.range(at:1))) ?? index + 1)
            cursor = NSMaxRange(item.range)
        }
        regex += NSRegularExpression.escapedPattern(for:text.substring(from:cursor).replacingOccurrences(of:"%%",with:"%")) + "$"
        guard let compiled = try? NSRegularExpression(pattern:regex) else {return nil}
        return Pattern(prefix:text.substring(to:tokens[0].range.location),regex:compiled,positions:positions,translated:value)
    }.sorted {$0.prefix.count > $1.prefix.count}

    public static func display(_ source: String, language: String? = nil) -> String {
        let selected = language.map {locale(for:$0)} ?? currentLocale
        guard selected.identifier.hasPrefix("en") else {return chinese[source] ?? source}
        if let direct = english[source] {return direct}
        guard source.range(of:#"\p{Han}"#,options:.regularExpression) != nil else {return source}
        for pattern in patterns where source.hasPrefix(pattern.prefix) {
            let value = source as NSString
            guard let match = pattern.regex.firstMatch(in:source,range:NSRange(location:0,length:value.length)) else {continue}
            var arguments: [Int:String] = [:]
            for (index,position) in pattern.positions.enumerated() {arguments[position] = value.substring(with:match.range(at:index + 1))}
            let format = pattern.translated as NSString
            let tokens = token.matches(in:pattern.translated,range:NSRange(location:0,length:format.length))
            var result = "";var cursor = 0
            for (index,item) in tokens.enumerated() {
                result += format.substring(with:NSRange(location:cursor,length:item.range.location-cursor))
                let position = item.range(at:1).location == NSNotFound ? index + 1:Int(format.substring(with:item.range(at:1))) ?? index + 1
                result += display(arguments[position] ?? "",language:"en")
                cursor = NSMaxRange(item.range)
            }
            result += format.substring(from:cursor)
            return result.replacingOccurrences(of:"%%",with:"%")
        }
        if source.contains("；") {
            return source.components(separatedBy:"；").map {display($0,language:"en")}.joined(separator:"; ")
        }
        return source
    }
}
