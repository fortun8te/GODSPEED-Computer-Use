import Foundation
import XCTest
@testable import OpenComputerUseKit

final class RankerReplayTests: XCTestCase {
    func testRealCandidateShape() throws {
        let cases: [(String,String,String?,[String])] = [
            ("Show the display arrangement","Arrange screens","Displays",["General","Displays","Next"]),
            ("Visit my sound preferences","Output volume","Sound",["Sound","Input","Open"]),
            ("Show keyboard shortcuts","Shortcut editor","Keyboard",["Language","Next","Keyboard"]),
            ("Open storage details","Storage overview","Storage",["Storage","Storage help","Open"]),
            ("Show mouse settings","Pointer speed","Mouse",["Mouse","Apply","Keyboard"]),
            ("Open my printer preferences","Printer queue","Printers",["Printers","Next","Sound"]),
            ("Ga naar mijn beeldscherm","Helderheid","Beeldscherm",["Open","Beeldscherm","Taal"]),
            ("Toon de instellingen voor geluid","Uitvoervolume","Geluid",["Geluid","Open","Help"]),
            ("Laat me de taal wijzigen","Regio","Taal",["Taal","Toetsenbord","Open"]),
            ("Ik zoek de batterij instellingen","Batterijstatus","Batterij",["Batterij","Open","Help"]),
            ("Find keyboard shortcuts","Shortcut editor",nil,["Keyboard warranty","Keyboard serial number","Open"]),
            ("Show the sound output controls","Volume level",nil,["Sound documentation","Next","Help"]),
            ("Open the display brightness panel","Brightness level",nil,["Display warranty","Display serial number"]),
            ("Show storage usage","Free space",nil,["Storage account billing","Open"]),
            ("Open the mouse settings","Pointer speed",nil,["Mouse","Mouse","Help"]),
            ("Do not open the sound panel","Volume level",nil,["Sound","Open"]),
            ("Ga niet naar de taal instellingen","Selecteer taal",nil,["Taal","Open"]),
            ("Show printer settings","Printer details",nil,["Printer help","Printer documentation","Next"])
        ]
        var lines = Data()
        for (goal,check,target,labels) in cases {
            let state = "App=Example (pid 111)\nWindow: Preferences\nWindow ID: 12\n" +
                labels.enumerated().map { "\($0.offset+1) button \($0.element)" }.joined(separator:"\n") +
                "\n8 scroll area Main"
            let options = HandoffTool.candidates(goal:goal,doneSummary:check,values:[],controls:HandoffTool.parseControls(state),
                                                tried:[],typedAny:false,scrollsDone:0)
            let ids = options.compactMap { Int($0.arguments["element_index"] as? String ?? "") }
            let view = RefereeView.prepare(state:state,goal:goal,doneWhen:check,optionIndexes:ids,limit:Referee.maxViewCharacters)
            XCTAssertTrue(options.contains { $0.kind == .scroll })
            let answer = target.flatMap { label in options.first { $0.targetLabel == label }?.id }
            if target != nil { XCTAssertNotNil(answer,goal) }
            let body: [String:Any] = ["goal":goal,"screen":view.text,"history":"","done_when":check,
                                      "options":options.map { ["id":$0.id,"text":$0.text] }]
            lines.append(try JSONSerialization.data(withJSONObject:["body":body,"expected":answer ?? "none"],options:.sortedKeys))
            lines.append(10)
        }
        if let file = ProcessInfo.processInfo.environment["GODSPEED_REPLAY_EXPORT"] {
            try lines.write(to:URL(fileURLWithPath:file),options:.atomic)
        }
    }
}
