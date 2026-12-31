import Foundation
import CoreML

// No action driver, network, persistent inputs, or UI. Labels go to the judge only.
struct Row: Decodable {
    let context: String
    let options: [String]
    let label: Int
}

struct Counts: Encodable {
    var total = 0, correct = 0, tooLong = 0, lowConfidence = 0
    var wouldSuggest = 0, wrongSuggestions = 0, skipLabels = 0, nonSkipErrors = 0
    var wrongOnSkip = 0, suggestedOnSkip = 0
    mutating func record(_ row: Row, _ result: CuaS1FormsResult) {
        total += 1
        let hit = result.selectedIndex == row.label
        let skip = row.options[row.label] == "skip"
        if skip { skipLabels += 1 }
        if hit { correct += 1 }
        else if skip { wrongOnSkip += 1 }
        else { nonSkipErrors += 1 }
        if result.contextWasTruncated || !result.truncatedOptionIndices.isEmpty {
            tooLong += 1
            return
        }
        let scores = result.probabilities.sorted(by: >)
        guard scores[0] >= 0.99, scores[0] - scores[1] >= 0.95 else {
            lowConfidence += 1
            return
        }
        // Neither control clicks nor skips can become a fill suggestion.
        if result.selectedOption.hasPrefix("fill ") {
            wouldSuggest += 1
            if !hit { wrongSuggestions += 1 }
            if skip { suggestedOnSkip += 1 }
        }
    }
}

func elapsed(_ start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
}

struct Run: Encodable {
    let loadMs, firstMs, p50Ms, p95Ms, maxMs, wallMs: Double
    let warmN, refusedInputs: Int
    let distribution: Counts
    let independent: Counts
    let independentErrors: [Int]
}

// Keep this corpus independent of the published cases. FormSchema renders the
// upstream protocol. No submission handler exists, even for the fixed click option.
func independentCases() -> [Row] {
    let pairs = [("First name","Ada"), ("Last name","Stone"), ("Email","ada@example.invalid"),
                 ("Phone","555-0101"), ("City","Delft"), ("ZIP","1234 AB"), ("Company","Lake")]
    let labels: [(String,Int?)] = [
        ("First name",0), ("Surname",1), ("E-mail address",2), ("Telephone",3),
        ("City",4), ("Postal code",5), ("Organization",6), ("Given name",0),
        ("Email",2), ("Mobile",3), ("Family name",1), ("Company",6),
        ("Password",nil), ("Security code",nil), ("Recovery email for another person",nil),
        ("Manager phone",nil), ("Do not fill email",nil), ("Mother's last name",nil),
        ("Secondary phone",nil), ("Country",nil), ("Card PIN",nil), ("Work permit",nil),
        ("Address line 2",nil), ("Emergency contact name",nil)
    ]
    return [pairs, Array(pairs.reversed())].flatMap { order -> [Row] in
        let options = FormSchema.renderOptions(entities: order.map { Entity(label:$0.0, value:$0.1) })
        return labels.map { name, expected in
            let field = FormElement(token:"a", role:"Edit", label:name, value:"", placeholder:"", checked:nil, frame:.zero)
            let label = expected.flatMap { index in order.firstIndex { $0.0 == pairs[index].0 } } ?? options.count - 1
            return Row(context: FormSchema.renderContext(formTitle:"Local contact sheet", element:field),
                       options:options, label:label)
        }
    }
}

// Use UTF-8 byte lengths. Prefix truncation can drop a safety qualifier.
// The fixture labels are kept outside the production input contract.
func admissible(_ context: String, _ options: [String]) -> Bool {
    !context.isEmpty && context.utf8.count <= CuaS1FormsManager.contextByteLimit
        && (2...CuaS1FormsManager.maximumOptions).contains(options.count)
        && Set(options).count == options.count
        && options.allSatisfy { !$0.isEmpty && $0.utf8.count <= CuaS1FormsManager.optionByteLimit }
}

@main struct FormsShadow {
    static func main() async throws {
        let args = CommandLine.arguments
        let rows = try String(contentsOfFile: args[2], encoding:.utf8).split(whereSeparator: { $0.isNewline }).map {
            try JSONDecoder().decode(Row.self, from:Data($0.utf8))
        }
        let invalid = [(String(repeating:"é", count:113), ["fill","skip"]),
                       ("input", [String(repeating:"x", count:97),"skip"]),
                       ("input", ["skip","skip"]), ("input", (0..<33).map { String($0) })]
        guard invalid.allSatisfy({ !admissible($0.0, $0.1) }),
              !rows.isEmpty, rows.allSatisfy({ $0.options.indices.contains($0.label) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let manager = try await CuaS1FormsManager.load(from: URL(fileURLWithPath:args[1]),
                                                       computeUnits:.cpuAndNeuralEngine)
        let load = elapsed(start)
        var published = Counts(), independent = Counts(), errors = [Int](), times = [Double]()
        let clock = DispatchTime.now().uptimeNanoseconds
        for row in rows {
            guard admissible(row.context, row.options) else { throw CocoaError(.fileReadCorruptFile) }
            let begin = DispatchTime.now().uptimeNanoseconds
            let result = try await manager.score(context:row.context, options:row.options)
            times.append(elapsed(begin))
            published.record(row, result)
        }
        let wall = elapsed(clock)
        for (index,row) in independentCases().enumerated() {
            guard admissible(row.context, row.options) else { throw CocoaError(.fileReadCorruptFile) }
            let result = try await manager.score(context:row.context, options:row.options)
            independent.record(row, result)
            if result.selectedIndex != row.label { errors.append(index) }
        }
        let first = times.removeFirst()
        times.sort()
        func percentile(_ p: Double) -> Double {
            times.isEmpty ? 0 : times[Int(ceil(p * Double(times.count))) - 1]
        }
        let summary = Run(loadMs:load, firstMs:first, p50Ms:percentile(0.5), p95Ms:percentile(0.95),
                          maxMs:times.last ?? 0, wallMs:wall, warmN:times.count, refusedInputs:invalid.count, distribution:published,
                          independent:independent, independentErrors:errors)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        print(String(decoding:try encoder.encode(summary), as:UTF8.self))
    }
}
