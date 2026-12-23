import Foundation

/// 生成密码: easy to read out and to type on any keyboard, such as
/// "bako-temi-ruso-finu-48". Eight syllables of 80 and two digits of 8
/// give about 2^56 choices.
enum PasswordMaker {
    // No c, q, x or y, which are spelled in more than one way, and no 0 or 1.
    private static let consonants = Array("bdfghjklmnprstvz")
    private static let vowels = Array("aeiou")
    private static let digits = Array("23456789")

    static func make() -> String {
        var random = SystemRandomNumberGenerator()
        func pick(_ from: [Character]) -> Character { from[Int.random(in: 0..<from.count, using: &random)] }
        let words = (0..<4).map { _ in String([pick(consonants), pick(vowels), pick(consonants), pick(vowels)]) }
        return (words + [String([pick(digits), pick(digits)])]).joined(separator: "-")
    }
}
