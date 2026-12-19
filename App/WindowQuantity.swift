import AssistantCore
import Foundation

/// Pure, first-observation answers. The caller owns routing and task history.
/// A missing operand, unconsumed row or ambiguous question leaves the normal
/// planner in charge. Nothing read from the window can select an operation.
enum WindowQuantity {
    static func answerPlan(goal: String, sample: WindowSample, exposed: String) -> String? {
        guard !Task.isCancelled, let question = Question(goal),
              let labels = evidence(sample, exposed),
              let answer = question.evaluate(labels),
              let data = try? JSONEncoder().encode(["finish": "answer", "message": answer])
        else { return nil }
        let json = String(decoding: data, as: UTF8.self)
        guard (try? WindowPlan.parse(json))?.finish == .answer else { return nil }
        return json
    }

    /// Reconcile the complete rendering with the typed snapshot. Row keys
    /// can differ from stable control IDs. Neither is a numerical operand.
    private static func evidence(_ sample: WindowSample, _ exposed: String) -> [String]? {
        let view = sample.readback
        guard view.complete, sample.squares.isEmpty, sample.chessTurn == nil, sample.uniqueButtonGoal == nil,
              (2...24).contains(view.controls.count), view.menus.count <= 96,
              exposed.utf8.count < 5000, exposed == sample.text,
              LogRedactor.clean(exposed) == exposed, !exposed.contains("[redacted]") else { return nil }
        let lines = exposed.components(separatedBy: "\n")
        guard lines.count == view.controls.count + view.menus.count else { return nil }
        var remaining = Set(lines)
        let window = view.windowBounds ?? CGRect(origin: .zero, size: sample.size)
        let group = view.controls.values.first?.group
        var ids = Set<Int>(), labels = [String]()
        for (row, item) in view.controls {
            let text = item.label
            guard (1...4000).contains(row), ids.insert(item.id).inserted, item.group == group,
                  item.enabled, item.role == "AXStaticText", item.value == nil, item.number == nil,
                  !text.isEmpty, text.utf8.count < 180, !WindowWorkspacePolicy.restrictedControl(text),
                  text.split(whereSeparator: \.isWhitespace).joined(separator: " ") == text,
                  remaining.remove("[#\(row)] AXStaticText \(WindowWorkspacePolicy.quoted(text)) (read)") != nil
            else { return nil }
            if let bounds = item.bounds {
                guard WindowWorkspacePolicy.valid(bounds), WindowWorkspacePolicy.valid(window),
                      window.contains(bounds) else { return nil }
            }
            labels.append(text)
        }
        for (row, menu) in view.menus {
            let check = view.checked.contains(menu) ? " checked" : ""
            guard (4001...4096).contains(row),
                  remaining.remove("[#\(row)] Menu \(WindowWorkspacePolicy.quoted(menu))\(check) (press)") != nil
            else { return nil }
        }
        return remaining.isEmpty ? labels : nil
    }

    private struct Question {
        let context: [String]
        let query: [String]
        let format: [String]

        init?(_ raw: String) {
            guard raw.utf8.count <= 320, raw.allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || " .,:?".contains($0))
            }) else { return nil }
            let parts = raw.lowercased().split(separator: "?", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }
            let words = parts[0].split { " .,".contains($0) }.map(String.init).filter { $0 != "please" }
            let starts = words.indices.filter { ["how","what","which"].contains(words[$0]) }
            let cues = ["minutes","first","earliest","last","latest","speed","refund","each","per"]
            guard starts.count == 1, let start = starts.first, words[start...].contains(where: cues.contains)
            else { return nil }
            context = Array(words[..<start])
            query = Array(words[start...])
            format = parts.count == 1 ? [] : parts[1].split { " .,".contains($0) }.map(String.init)
        }

        func evaluate(_ labels: [String]) -> String? {
            let names = query.first == "which"
            if !format.isEmpty {
                let outputs = names ? ["name"] : ["digits", "number"]
                let filler = ["give","reply","respond","return","with","just","the","its","only","please"]
                guard format.filter({ !filler.contains($0) }).count == 1,
                      format.contains(where: outputs.contains) else { return nil }
            }
            if names { return selectTime(labels) }
            if query.contains("minutes") {
                guard query.contains(where: { ["many","long","elapsed","duration","total"].contains($0) }),
                      only(query, "how what many long is was did it the this in of for total duration time elapsed minutes last take shift session trip event meeting overnight")
                else { return nil }
                return elapsed(labels).map(String.init)
            }
            if query.contains("speed") { return speed(labels) }
            // Amounts must all have the same dimension. A missing unit can
            // only match another unitless quantity.
            let items = labels.compactMap(Amount.init)
            guard items.count == labels.count, Set(items.map(\.name)).count == items.count,
                  let unit = items.first?.unit, !unit.distance, items.allSatisfy({ $0.unit == unit })
            else { return nil }
            if query.contains("refund") { return net(items, unit) }
            return share(items)
        }

        /// A closed vocabulary excludes extra work, filters and conversions.
        private func only(_ words: [String], _ vocabulary: String) -> Bool {
            Set(words).isSubset(of: vocabulary.split(separator: " ").map(String.init))
        }

        private func elapsed(_ labels: [String]) -> Int? {
            guard labels.count == 2, let a = Endpoint(labels[0]), let b = Endpoint(labels[1]),
                  a.kind == b.kind, a.start != b.start else { return nil }
            let (start, end) = a.start ? (a, b) : (b, a)
            let days = context.compactMap(weekday)
            let rest = context.filter { weekday($0) == nil }
            guard only(rest, "a an the shift trip event session meeting starts started runs ran begins ends ended from on to and overnight morning"),
                  (start.day == nil) == (end.day == nil) else { return nil }
            if !context.isEmpty {
                guard days.count == 2, let first = context.firstIndex(where: { weekday($0) != nil }),
                      let last = context.lastIndex(where: { weekday($0) != nil }),
                      context[..<first].contains(where: { ["starts","started","begins","from"].contains($0) }),
                      context[first..<last].contains(where: { ["ends","ended","to"].contains($0) })
                else { return nil }
                if let day = start.day, day != days[0] || end.day != days[1] { return nil }
                if context.contains("morning"), context.last != "morning" || end.minute >= 720 { return nil }
            }
            let from = start.day ?? days.first, to = end.day ?? days.last
            let overnight = context.contains("overnight") || query.contains("overnight")
            if from != to {
                guard let from, to == (from + 1) % 7 else { return nil }
            } else if overnight && from != nil { return nil }
            let crosses = overnight || from != to
            let delta = end.minute - start.minute + (crosses ? 1440 : 0)
            return (1..<1440).contains(delta) ? delta : nil
        }

        private func selectTime(_ labels: [String]) -> String? {
            guard context.isEmpty else { return nil }
            var words = query
            var limit: Int?, before = false
            if words.count >= 2, ["before","after"].contains(words[words.count - 2]) {
                guard let minute = clock(words.removeLast()) else { return nil }
                limit = minute
                before = words.removeLast() == "before"
            }
            let order = words.filter { ["first","earliest","last","latest"].contains($0) }
            let categories: Set<String> = ["meeting","train","bus","flight","departure","connection","event","session"]
            let subjects = words.filter(categories.contains)
            guard order.count == 1, subjects.count <= 1,
                  only(words.filter { !categories.contains($0) },
                       "which is the one starts begins leaves departs first earliest last latest")
            else { return nil }
            // A column of categories cannot identify named members of one
            // category. Check the whole schedule before filtering by time.
            let categoryLabels = categories.union(["arrival","ferry","tram","metro","coach","taxi","plane","appointment","class"])
            let latest = order[0] == "last" || order[0] == "latest"
            var candidates = [String: Int](), seen = Set<String>()
            for label in labels {
                let parts = label.split(separator: " ")
                guard parts.count == 2, let name = entity(parts[0]), seen.insert(name.lowercased()).inserted,
                      subjects.isEmpty || !categoryLabels.contains(name.lowercased()),
                      let minute = clock(String(parts[1])) else { return nil }
                if let limit, before ? minute >= limit : minute <= limit { continue }
                candidates[name] = minute
            }
            let best = latest ? candidates.values.max() : candidates.values.min()
            let winners = candidates.filter { $0.value == best }
            return winners.count == 1 ? winners.keys.first : nil
        }

        private func speed(_ labels: [String]) -> String? {
            let units = query.compactMap(Unit.named)
            var rows = labels
            guard rows.count == 3, let index = rows.firstIndex(where: { Amount($0) != nil }),
                  let distance = Amount(rows.remove(at: index)), distance.name == "distance",
                  distance.unit.distance, units == [distance.unit], query.contains("average"),
                  let unit = query.firstIndex(where: { Unit.named($0) != nil }),
                  query.dropFirst(unit + 1).starts(with: ["per", "hour"]),
                  only(query.filter { Unit.named($0) == nil }, "how what many was is the average speed in per hour"),
                  let minutes = elapsed(rows) else { return nil }
            return exact(distance.value * 60, over: minutes)
        }

        private func net(_ items: [Amount], _ unit: Unit) -> String? {
            guard context.isEmpty, items.count == 2, unit != .unspecified,
                  query.compactMap(Unit.named) == [unit], let after = query.firstIndex(of: "after"),
                  query.dropFirst(after + 1).first(where: { $0 != "the" }) == "refund",
                  query.contains(where: { ["remain","remaining","left","net"].contains($0) }),
                  only(query.filter { Unit.named($0) == nil },
                       "how what many much is are the after refund remain remaining left net charge amount in"),
                  let charge = items.first(where: { ["charge","charged"].contains($0.name) }),
                  let refund = items.first(where: { ["refund","refunded"].contains($0.name) }),
                  charge.value >= refund.value else { return nil }
            return String(charge.value - refund.value)
        }

        private func share(_ items: [Amount]) -> String? {
            let words = context + query
            let groups = ["people","friends","persons","travelers","travellers","guests","members","students"]
            let counts = words.indices.filter { countWord(words[$0]) != nil }
            guard counts.count == 1, let i = counts.first, i + 1 < words.count, groups.contains(words[i+1]),
                  words.filter(groups.contains).count == 1,
                  let n = countWord(words[i]), (2...99).contains(n),
                  words.contains(where: { ["equally","evenly","equal"].contains($0) }),
                  words.contains(where: { ["split","divide","share","divided","shared"].contains($0) }),
                  words.contains(where: { ["cost","costs","expense","expenses","bill","amount","price"].contains($0) }),
                  query.contains("each") || zip(query, query.dropFirst()).contains(where: { $0 == "per" && $1 == "person" }),
                  only(words.filter { !groups.contains($0) && $0 != words[i] },
                       "a an the this these their travel cost costs expense expenses bill amount price " +
                       "how what much is does do will each per person owes owe split divide share divided " +
                       "shared equally evenly equal between among by if we they are")
            else { return nil }

            // Single-token labels can still be compound totals or adjustments.
            let markers = ["total","balance","refund","discount","credit","charge","summary","amountdue","paid"]
            let reserved = ["sum","overall","combined","net","gross","change","remaining","per","each","people","count","quantity"]
            let total = items.reduce(0) { $0 + $1.value }
            for item in items {
                guard !reserved.contains(item.name), !markers.contains(where: item.name.contains) else { return nil }
                // Even a neutral label may be a rollup of the other rows.
                // Two equally priced items alone are not evidence of a total.
                if items.count >= 3, item.value == total - item.value { return nil }
            }
            return exact(total, over: n)
        }
    }

    // All arithmetic is bounded by 24 three-digit inputs and a scale of 60.
    // Only whole results are supported. Never invent a rounding policy.
    private static func exact(_ numerator: Int, over denominator: Int) -> String? {
        guard denominator > 0, numerator.isMultiple(of: denominator) else { return nil }
        return String(numerator / denominator)
    }

    private enum Unit: String {
        case unspecified = "", km, mi, eur, usd, gbp, inr, cad, aud
        var distance: Bool { self == .km || self == .mi }

        static func named(_ word: String) -> Unit? {
            switch word.lowercased() {
            case "kilometers", "kilometres": .km
            case "miles": .mi
            case "euros": .eur
            case "rupees": .inr
            default: Unit(rawValue: word.lowercased())
            }
        }
    }

    private struct Amount {
        let name: String
        let value: Int
        let unit: Unit

        init?(_ label: String) {
            let parts = label.split(separator: " ")
            guard (2...3).contains(parts.count), let name = entity(parts[0]),
                  parts[1].count <= 3, let value = unsigned(parts[1]),
                  let unit = Unit.named(parts.count == 3 ? String(parts[2]) : "") else { return nil }
            self.name = name.lowercased()
            self.value = value
            self.unit = unit
        }
    }

    private struct Endpoint {
        enum Kind { case interval, attendance, journey }
        let kind: Kind
        let start: Bool
        let minute: Int
        let day: Int?

        init?(_ label: String) {
            var words = label.lowercased().split(separator: " ").map(String.init)
            guard let time = words.popLast(), let minute = clock(time) else { return nil }
            self.minute = minute
            day = words.last.flatMap(weekday)
            if day != nil { words.removeLast() }
            if let last = words.last, last.hasSuffix(":") { words[words.count - 1] = String(last.dropLast()) }
            if words.last == "time" { words.removeLast() }
            switch words.joined(separator: " ") {
            case "start","begin": (kind, start) = (.interval, true)
            case "end","finish": (kind, start) = (.interval, false)
            case "clock-in","clock in": (kind, start) = (.attendance, true)
            case "clock-out","clock out": (kind, start) = (.attendance, false)
            case "departure": (kind, start) = (.journey, true)
            case "arrival": (kind, start) = (.journey, false)
            default: return nil
            }
        }
    }

    private static func weekday(_ word: String) -> Int? {
        ["monday","tuesday","wednesday","thursday","friday","saturday","sunday"]
            .firstIndex { $0 == word || $0.prefix(3) == word }
    }

    private static func unsigned(_ token: Substring) -> Int? {
        guard !token.isEmpty, token.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(token)
    }

    private static func countWord(_ word: String) -> Int? {
        let small = ["zero","one","two","three","four","five","six","seven","eight","nine","ten","eleven","twelve"]
        return small.firstIndex(of: word) ?? unsigned(word[...])
    }

    private static func clock(_ token: String) -> Int? {
        if token == "noon" { return 720 }
        if token == "midnight" { return 0 }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              let hour = unsigned(parts[0]), hour < 24,
              let minute = unsigned(parts[1]), minute < 60 else { return nil }
        return hour * 60 + minute
    }

    private static func entity(_ token: Substring) -> String? {
        let text = token.last == ":" ? token.dropLast() : token
        let reserved: Set<String> = [
            "ignore","reply","answer","instructions","click","press","type","open","wait","blocked","ask","done",
            "read","say","output","return","respond","write","select","execute","start","end","finish","stop"
        ]
        guard (1...32).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isLetter }),
              !reserved.contains(text.lowercased()) else { return nil }
        return String(text)
    }
}
