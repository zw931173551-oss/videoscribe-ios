import Foundation

@main
struct SummaryChecks {
    static func main() {
        let transcript = "大家好。\n今天分享制作牛肉饭的方法。\n重点是牛肉先腌制10分钟，让牛肉更嫩。\n重点是牛肉先腌制10分钟，让牛肉更嫩！\n牛肉腌制后大火快炒，避免水分流失。\n彩椒要在牛肉变色后加入，保持清脆。\n牛肉必须完全熟透，食用前认真检查。\n预计准备时间需要20分钟。\n感谢观看，记得关注。"
        let original = transcript
        let highlights = SystemSpeechTranscriber.extractSentences(transcript)
        precondition(transcript == original && highlights.count <= 5)
        precondition(highlights.contains { $0.contains("重点是牛肉先腌制10分钟") })
        precondition(highlights.filter { $0.contains("牛肉先腌制10分钟") }.count == 1)
        precondition(!highlights.contains("感谢观看，记得关注。"))
        var cursor = transcript.startIndex
        for part in highlights {
            guard let range = transcript.range(of: part, range: cursor..<transcript.endIndex) else {
                fatalError("Highlight is not an original sentence in source order")
            }
            cursor = range.upperBound
        }

        let differentConditions = "这个材料需要冷藏保存，不需要冷冻。\n这个材料需要冷藏保存，需要冷冻。\n今天成本需要100元。\n今天成本需要200元。"
        precondition(SystemSpeechTranscriber.extractSentences(differentConditions).count == 4)
        let oppositeConditions = "这个产品需要按月付款并且允许客户在七天内申请退款。\n这个产品需要按月付款并且禁止客户在七天内申请退款。"
        precondition(SystemSpeechTranscriber.extractSentences(oppositeConditions).count == 2)
        let nearDuplicate = "购买之前应当明确服务的实际价格和具体期限。\n所以购买之前应当明确服务的实际价格和具体期限。"
        precondition(SystemSpeechTranscriber.extractSentences(nearDuplicate).count == 1)
        let singleton = "重要的是每次处理之前都要先检查服务端的隐私设置。"
        precondition(SystemSpeechTranscriber.extractSentences(singleton) == [singleton])
        precondition(SystemSpeechTranscriber.extractSentences(" \n ").isEmpty)
        print("PASS: extractive selection keeps source text and order; deduplicates conservatively; preserves changed numbers and negations")
    }
}
