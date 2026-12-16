#if CLOUDY_MEASURE
import SwiftUI
import AssistantCore
import AssistantControl
import AssistantScreenText

/// Only compiled into a local measurement build. All utterances go through
/// the live session. Never invoke a command from the reference phrase.
struct VoiceBenchPanel:View {
    enum Scenario {case serial, notes, burst, interrupt, overlap, followUp}
    let session:ComposerSession
    let preferences:SettingsStore
    @State private var job:Task<Void,Never>?
    @State private var report = "Idle"
    @State private var profile = ""
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            Text("Live benchmark · generated audio only").font(.headline)
            Text("Opens Chrome, then draws a star. Sends your active display and focused text to OpenAI. Up to 2 desktop calls.").font(.caption)
            Button("Time Chrome and a star") { run(["Open Chrome","Draw a star"],limit:2) }
                .disabled(job != nil)
            HStack {
                TextField("Exact existing Chrome profile",text:$profile)
                Button("Time profile switch · up to 8 calls") {
                    run(["Open Chrome and use my \(profile) profile"],limit:8)
                }.disabled(job != nil || profile.isEmpty || !profile.allSatisfy(\.isLetter) || profile.count > 25)
            }
            HStack {
                Button("Webcam turn") { run(["Open webcam"],limit:0) }
                Button("Notes and follow-up") {
                    run(["Open Notes and write a shopping list with milk, eggs and bread","Now close it"],limit:8,scenario:.notes)
                }
                Button("Close Notes only") {run(["Now close it"],limit:4,scenario:.followUp)}
                Button("Burst of ten") {
                    run(["Wait for thirty seconds then draw a circle"]+Array(repeating:"Open Chrome",count:9),limit:3,scenario:.burst)
                }
                Button("Stop and resume") {
                    run(["Wait for thirty seconds then draw a circle","Open Chrome","Stop"],limit:2,scenario:.interrupt)
                }
                Button("Talk over reply") {run(["Open Chrome"],limit:0,scenario:.overlap)}
            }.disabled(job != nil)
            if job != nil {Button("End benchmark") {job?.cancel()}}
            Text(report).font(.system(size:11,design:.monospaced)).textSelection(.enabled).accessibilityIdentifier("benchmark.result")
        }.onDisappear {job?.cancel()}
    }
    func run(_ script:[String],limit:Int,scenario:Scenario = .serial) {
        guard job == nil,!session.busy,session.draft.isEmpty else {report = "Cloudy is busy";return}
        report = "Generating local speech"
        job = Task { @MainActor in
            defer {job = nil}
            do {report = try await measure(script,limit:limit,scenario:scenario)}
            catch {report = "Stopped · "+((error as? LocalizedError)?.errorDescription ?? "Test interrupted")+" · total calls \(AgentBudget.shared.used)"}
        }
    }
    private func measure(_ script:[String],limit:Int,scenario:Scenario) async throws -> String {
        var clips:[Data] = [],rate:UInt32 = 0
        var generated:[String:Data] = [:]
        for phrase in script {
            if let cached = generated[phrase] {clips.append(cached);continue}
            let (data,hz) = try await VoiceDiagnostics.synthesize(phrase)
            guard rate == 0 || rate == hz else {throw VoiceFlowIssue.input}
            rate = hz;clips.append(data);generated[phrase] = data
        }
        let start = DispatchTime.now().uptimeNanoseconds
        func ms() -> Int {Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000)}
        let budget = AgentBudget.shared, ceiling = budget.ceiling
        // A budget of zero means unlimited in production. For the no-call
        // runs reject nonlocal speech and disable any candidate planning.
        budget.ceiling = min(ceiling == 0 ? 40 : ceiling,max(1,budget.used+limit))
        defer {budget.ceiling = ceiling}
        let source = try GeneratedVoice(rate:rate)
        var ready = false, mismatch = false, index = 0, tasks = 0, finals:[Int] = []
        var local = [Int](),begins = [Int](),vad = [Int](), action = [Int](), steps = [String](), lines = [String]()
        var finished = false,ok = false, calls = 0
        func norm(_ s:String)->String {
            s.lowercased().filter{$0.isLetter || $0.isNumber}.replacingOccurrences(of:"thirty",with:"30")
        }
        let burst = scenario == .burst || scenario == .interrupt
        var heldCommand = false,newNote = false, didWrite = false, noteVerified = false, cut = -1, didSpeak = false
        var started:[Int] = [], ended:[Int] = [], success:[Bool] = [], turns:[Int] = [], cancel = -1
        var active = 0, maxActive = 0, maxQueue = 0
        let notePID = "com.apple.Notes"
        func noteBody() -> String? {
            guard let front = NSWorkspace.shared.frontmostApplication,front.bundleIdentifier == notePID else {return nil}
            let app = AXUIElementCreateApplication(front.processIdentifier)
            var target:CFTypeRef?,role:CFTypeRef?,value:CFTypeRef?
            guard AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&target) == .success,
                  let target,CFGetTypeID(target) == AXUIElementGetTypeID() else {return nil}
            let field = target as! AXUIElement
            guard AXUIElementCopyAttributeValue(field,kAXRoleAttribute as CFString,&role) == .success,role as? String == "AXTextArea" else {return nil}
            if AXUIElementCopyAttributeValue(field,kAXValueAttribute as CFString,&value) == .success {
                if let text = value as? String {return text}
                if let attributed = value as? NSAttributedString {return attributed.string}
            }
            var count:CFTypeRef?
            if AXUIElementCopyAttributeValue(field,kAXNumberOfCharactersAttribute as CFString,&count) == .success,
               (count as? NSNumber)?.intValue == 0 {return ""}
            return nil
        }
        func hasItems(_ value:String)->Bool {
            let words = Set(value.lowercased().split(whereSeparator:{!$0.isLetter}).map(String.init))
            return ["milk","eggs","bread"].allSatisfy(words.contains)
        }
        var candidate = [Int:Int](), mismatchWords = 0
        if scenario == .followUp {
            guard hasItems(noteBody() ?? "") else {return "Shopping list is not in focus."}
            noteVerified = true
            newNote = true
            didWrite = true
        }
        let live = try session.measureVoice(source.sample,store:preferences,expected:{ value in
            let match = limit > 0 && index < script.count && norm(value) == norm(script[index])
            if match && candidate[index] == nil {candidate[index] = ms()}
            return match
        }) { value in
            guard index < script.count, norm(value) == norm(script[index]) else {mismatchWords = value.split(whereSeparator:\.isWhitespace).count;mismatch = true;return false}
            if limit == 0 && InstantCommand.parse(value) == nil {mismatch = true;return false}
            finals.append(ms());index += 1;return true
        }
        live.onReady = { ready = true }
        live.onLocalEnd = {local.append(ms())}
        live.onLocalSpeech = {begins.append(ms())}
        session.onStep = {step,cap,exec in
            action.append(ms());steps.append("\(step):\(cap)/\(exec)")
        }
        session.onCommand = { tag in steps.append(tag == "dispatch" || tag == "first chunk" ? tag+"@"+String(ms()) : tag) }
        session.measureGuard = { c,frame in
            if c.kind == .release {heldCommand = false;return}
            if c.kind == .inspect {return}
            if burst {
                guard c.kind == .sleep || c.kind == .wait || c.drawing else {throw AgentFailure.blocked}
            }
            if scenario == .notes || scenario == .followUp {
                if let name = c.options["openApp"],name.lowercased()=="notes",!newNote {return}
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == notePID else {throw AgentFailure.blocked}
                if c.kind == .hold,c.name.lowercased() == "command" {heldCommand = true;return}
                if c.kind == .press,heldCommand,c.name.lowercased() == "n",!newNote {newNote = true;return}
                if c.kind == .press,heldCommand,["q","w"].contains(c.name.lowercased()),noteVerified {return}
                if c.kind == .sleep {return}
                if c.kind == .press,let item = c.options["element"].flatMap(Int.init),frame.ax.nodes.indices.contains(item-1),
                   frame.ax.nodes[item-1].role == "AXButton",["newnote","createnewnote","composenewnote"].contains(norm(frame.ax.nodes[item-1].label)),!newNote {newNote = true;return}
                let editor = noteBody()?.trimmingCharacters(in:.whitespacesAndNewlines)
                let focused = c.options["element"].flatMap(Int.init).map { n in
                    frame.ax.nodes.indices.contains(n-1) && frame.ax.nodes[n-1].state.contains("focused")
                } ?? true
                if c.kind == .press,c.options["operation"] == "focus",focused,editor == "",newNote {return}
                if c.kind == .text,newNote,!didWrite,hasItems(c.text),focused,editor == "" {
                    didWrite = true;return
                }
                steps.append("guard \(c.kind.rawValue) focused \(focused) empty \(editor == "") editor \(editor != nil) list \(hasItems(c.text))")
                throw AgentFailure.blocked
            }
        }
        session.measureTurn = {turns.append($0)}
        session.measureCancel = {if active > 0 {cancel = ms();active -= 1}}
        session.onTaskStart = {tasks += 1;started.append(ms());active += 1;maxActive = max(active,maxActive)}
        session.onTaskEnd = {pass,_,count in
            finished = true;ok = pass;calls = count;ended.append(ms());success.append(pass);active -= 1
        }
        defer {
            source.stop()
            session.measureTurn = {_ in};session.measureGuard = {_,_ in};session.measureCancel = {}
            session.onCommand = {_ in};session.onStep = {_,_,_ in};session.onTaskStart = {};session.onTaskEnd = {_,_,_ in}
            if session.autoAsk {session.stop()}
        }
        source.start()
        report = "Connecting · no room audio"
        for _ in 0..<900 where !ready && session.autoAsk {try await Task.sleep(for:.milliseconds(20))}
        guard ready else {return "Not connected · total \(budget.used)"}
        func summary()->String {"Tasks \(tasks) · total calls this launch \(budget.used) · generated session \(ms()) ms"}
        if burst {
            var ends:[Int] = []
            for (i,clip) in clips.enumerated() {
                try Task.checkCancellation()
                if mismatch || !session.autoAsk || session.pausedRequest != nil || !ended.isEmpty {break}
                report = "Testing burst \(i+1) · queued \(session.queuedSpeech.count) · total calls \(budget.used)"
                try await source.speak(clip)
                ends.append(ms())
                if i == 0 {
                    let attemptTicks = scenario == .interrupt ? 225 : 550
                    for _ in 0..<attemptTicks where action.isEmpty && ended.isEmpty && !mismatch {try await Task.sleep(for:.milliseconds(20))}
                    if scenario == .burst && !(steps.contains("sleep") || steps.contains("wait")) {break}
                    if active != 1 || !session.agentActive {break}
                } else if i+1 < clips.count {
                    if scenario == .interrupt {
                        for _ in 0..<200 where session.queuedSpeech.isEmpty && !mismatch {try await Task.sleep(for:.milliseconds(20))}
                        guard !session.queuedSpeech.isEmpty else {break}
                    } else {try await Task.sleep(for:.milliseconds(760))}
                }
                maxQueue = max(maxQueue,session.queuedSpeech.count)
            }
            for _ in 0..<2300 {
                maxQueue = max(maxQueue,session.queuedSpeech.count)
                if mismatch || !session.autoAsk || session.pausedRequest != nil || ms() > 59000 {break}
                if scenario == .interrupt ? (!ended.isEmpty || (ends.last.map{ms()-$0 > 6000} ?? false)) : ended.count >= script.count {break}
                try await Task.sleep(for:.milliseconds(20))
            }
            if scenario == .interrupt && !ended.isEmpty {try await Task.sleep(for:.milliseconds(1500))}
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.google.Chrome"
            let cancelled = cancel > 0 ? cancel-(ends.last ?? 0) : -1
            return "Burst mismatch \(mismatch) order \(turns) queued \(maxQueue) concurrent \(maxActive) successes \(success.filter{$0}.count) Chrome \(front) cancel lag \(cancelled)\nAudio \(ends) local \(local) VAD start \(begins) accepted \(finals)\nStarts \(started) ends \(ended) action \(action.first ?? -1) steps \(steps.joined(separator:","))\n"+summary()
        }
        for (i,clip) in clips.enumerated() {
            try Task.checkCancellation()
            finished = false;ok = false;steps = [];action = [];calls = 0
            report = "Testing \(i+1) of \(script.count) · total calls \(budget.used)"
            var monitor:Task<Void,Never>?
            if scenario == .overlap {
                session.speakSample()
                try await Task.sleep(for:.milliseconds(750))
                didSpeak = session.measuringSpeech
                let onset = ms()
                monitor = Task { @MainActor in
                    while !Task.isCancelled && session.measuringSpeech && ms()-onset < 4000 {try? await Task.sleep(for:.milliseconds(5))}
                    if !Task.isCancelled && !session.measuringSpeech {cut = ms()-onset}
                }
            }
            defer {monitor?.cancel()}
            try await source.speak(clip)
            let end = ms()
            for _ in 0..<2600 {
                if finished || mismatch || !session.autoAsk || session.pausedRequest != nil || ms()>70000 {break}
                try await Task.sleep(for:.milliseconds(25))
            }
            if script[i] == "Open webcam" || script[i] == "Open Chrome" {
                let wanted = script[i] == "Open Chrome" ? "com.google.Chrome" : "com.apple.PhotoBooth"
                for _ in 0..<100 where NSWorkspace.shared.frontmostApplication?.bundleIdentifier != wanted && ok {
                    try await Task.sleep(for:.milliseconds(10))
                }
            }
            let front = NSWorkspace.shared.frontmostApplication
            let outcome = mismatch ? "transcript mismatch (\(mismatchWords) words)" : session.pausedRequest != nil ? "paused" : !finished ? "incomplete" : !ok ? "failure" : "complete"
            var receipt = ""
            if script[i] == "Open Chrome" {receipt = "Chrome front \(front?.bundleIdentifier == "com.google.Chrome")"}
            if scenario == .overlap {receipt += " speaking \(didSpeak) cut \(cut) ms from onset"}
            if script[i] == "Open webcam" {receipt = "Photo Booth front \(front?.bundleIdentifier == "com.apple.PhotoBooth")"}
            if scenario == .notes || scenario == .followUp {
                if i == 0 && scenario == .notes {
                    noteVerified = newNote && didWrite && hasItems(noteBody() ?? "")
                    receipt = "new \(newNote) inserted \(didWrite) verified \(noteVerified)"
                } else {
                    receipt = "Notes quit \(NSRunningApplication.runningApplications(withBundleIdentifier:notePID).isEmpty) focus left \(front?.bundleIdentifier != notePID)"
                }
            }
            if script[i] == "Draw a star" {receipt = "ink \(session.annotationSummary.prefix(70))"}
            if script[i].hasSuffix(" profile"),front?.bundleIdentifier == "com.google.Chrome",let front {
                receipt = await ChromeProfiles.checkedState(request:script[i],browserPID:front.processIdentifier) ?? "No checked-state evidence"
            }
            func lag(_ times:[Int],_ n:Int)->Int {times.indices.contains(n) ? times[n]-end : -1}
            lines.append("\(i+1) \(outcome) \(receipt) local \(lag(local,i)) start \(lag(begins,i)) plan \(candidate[i].map{$0-end} ?? -1) VAD \(lag(vad,i)) final \(lag(finals,i)) action \(lag(action,0)) end \(ms()-end) steps \(steps.joined(separator:",")) calls \(calls)")
            if mismatch || (scenario == .notes ? !noteVerified : !ok) {break}
        }
        return lines.joined(separator:"\n")+"\nTasks \(tasks) · total calls this launch \(budget.used) · generated session \(ms()) ms"
    }
}
#endif
