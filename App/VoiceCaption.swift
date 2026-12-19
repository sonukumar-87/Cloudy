import Foundation
import Speech
import AVFAudio
import CoreMedia
import AssistantCore

/// Keep committed words, manual stops and short noise intervals on one clock.
struct CaptionBoundary {
    private var through:CMTime?
    private var manualCut:CMTime?
    private var expiredThrough:CMTime?
    private var discarded=[Range<Int>]()
    private(set) var retainedStart:Int?

    mutating func retireSpeech(through sample:Int) {
        let cut=CMTime(value:Int64(sample),timescale:16000)
        manualCut=cut
        through=cut
        expiredThrough=nil
        discarded.removeAll()
        retainedStart=nil
    }

    // A rejected onset can follow a valid pause whose final has yet to
    // arrive. Keep holes in the timeline instead of moving the final cursor.
    mutating func discardNoise(_ samples:Range<Int>) {
        if let last=discarded.last,last.upperBound==samples.lowerBound {
            discarded[discarded.count-1]=last.lowerBound..<samples.upperBound
            return
        }
        discarded.append(samples)
        // Bound timing history like the pending pause list. Once a gap ages
        // out, never accept an even older replay as a new command.
        if discarded.count>32 {
            let end=CMTime(value:Int64(discarded.removeFirst().upperBound),timescale:16000)
            // Padding can extend a replay past the normal final cursor.
            // Keep one hard lower bound even after the interval is gone.
            expiredThrough=end
            through=max(through ?? end,end)
        }
    }

    // A decoder range may include padding beyond the pause that owns it.
    // Keep the next turn's timed runs available even if they arrive shorter.
    mutating func limitFinal(to sample:Int) {
        let limit=CMTime(value:Int64(sample),timescale:16000)
        if let through,through>limit {self.through=limit}
    }

    mutating func portion(_ text:AttributedString,range:CMTimeRange,final:Bool) -> String? {
        retainedStart=nil
        let valid = range.start.isNumeric && range.duration.isNumeric && range.duration > .zero
        var start = text.startIndex
        // A cumulative result can include stopped or discarded words. Only
        // timed runs can establish a fresh suffix. A result entirely before
        // the discarded interval can still resolve its own pause.
        var excludedThrough=valid ? (expiredThrough ?? manualCut) : manualCut
        if valid,!discarded.isEmpty,let span=CaptionAudio.sampleRange(range),
           let gap=discarded.last(where:{$0.lowerBound<span.upperBound}) {
            excludedThrough=CMTime(value:Int64(gap.upperBound),timescale:16000)
        }
        if let excludedThrough {
            guard valid,range.end>excludedThrough else {return nil}
            let crossing=range.start<excludedThrough
            for run in text.runs {
                guard let time=run.audioTimeRange,time.start.isNumeric,
                      time.duration.isNumeric,time.duration > .zero else {
                    if crossing,text[run.range].characters.contains(where:{$0.isLetter || $0.isNumber}) {return nil}
                    continue
                }
                // Only a leading prefix may be retired. A stale word after
                // fresh words makes the result ambiguous. Leave the cursor
                // unchanged so a corrected final at the same end can win.
                if crossing,retainedStart==nil,time.end<=excludedThrough {continue}
                guard time.start>=excludedThrough,time.end<=range.end else {return nil}
                if crossing,retainedStart==nil {
                    start=run.range.lowerBound
                    retainedStart=CaptionAudio.sampleRange(time)?.lowerBound
                }
            }
            if crossing,retainedStart==nil {return nil}
        }
        if valid,let through {
            guard range.end > through else {
                if final { MicTrace.shared.event("caption_already_final") }
                return nil
            }
            if range.start < through {
                // Trim only leading runs that are demonstrably old. A word
                // straddling this boundary belongs to the new result. Never
                // guess a word boundary based on text length or similarity.
                var oldEnd:AttributedString.Index?
                for run in text[start...].runs {
                    guard let time=run.audioTimeRange,time.start.isNumeric,
                          time.duration.isNumeric,time.duration > .zero else {continue}
                    if time.end > through {
                        // A cumulative range can begin in an earlier turn.
                        // Only timed runs can establish a newer origin.
                        if time.start>=through {retainedStart=CaptionAudio.sampleRange(time)?.lowerBound}
                        break
                    }
                    oldEnd=run.range.upperBound
                }
                if let oldEnd {
                    start=max(start,oldEnd)
                    if final { MicTrace.shared.event("caption_overlap_trimmed") }
                }
            }
        }
        let words=String(text[start...].characters).trimmingCharacters(in:.whitespacesAndNewlines)
        // An entirely retired replay cannot advance past the owning pause.
        guard words.contains(where:{$0.isLetter || $0.isNumber}) else {return nil}
        if final && valid { through=range.end }
        return words
    }
}


/// The encoder sees exactly the same mono 16 kHz samples as Dictation.
/// Carry both the fractional step and the last sample across packet edges.
struct VoiceResampler {
    private var pending=[Int16]()
    private var sourceRate=0
    private var offset=0.0
    mutating func convert(_ bytes:Data,rate:UInt32)->[Int16] {
        guard bytes.count>=2,rate>=8000,rate<=192000 else {return []}
        if sourceRate != Int(rate) {pending.removeAll();offset=0;sourceRate=Int(rate)}
        bytes.withUnsafeBytes { raw in
            for i in stride(from:0,to:raw.count-1,by:2) {
                pending.append(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i,as:Int16.self)))
            }
        }
        let step=Double(rate)/16000
        var output=[Int16]()
        output.reserveCapacity(Int(ceil(Double(pending.count)/step)))
        while offset+step<=Double(pending.count) {
            let until=offset+step
            var v=0.0
            while offset<until {
                let i=Int(offset),edge=min(Double(i+1),until)
                v+=Double(pending[i])*(edge-offset)
                offset=edge
            }
            output.append(Int16(clamping:Int((v/step).rounded())))
        }
        let used=Int(offset)
        pending.removeFirst(used)
        offset-=Double(used)
        return output
    }
}

/// Keep the detector's intervals separate from the recognizer's ranges.
/// Apple can return a clipped word well after another speaker has started.
struct CaptionSpeech {
    private(set) var onset:Int?
    private var pauses=[(voice:Range<Int>,cut:Int)]()
    private var measured:(signal:Int,end:Int)?
    mutating func begin(_ start:Int) {
        onset=start
        measured=nil
    }
    mutating func observe(signalEnd:Int,through end:Int) {
        guard let onset,signalEnd>onset,signalEnd<=end else {return}
        measured=(signalEnd,end)
    }
    // Key release flushes the entire decoder buffer. Only use a detector
    // reading that covers that same buffer, never one from before the drain.
    @discardableResult mutating func release(through end:Int) -> Int? {
        guard onset != nil,let measured,measured.end==end else {return nil}
        close(signalEnd:measured.signal,through:end)
        return measured.signal
    }
    mutating func close(signalEnd:Int,through cut:Int) {
        guard let start=onset else {return}
        onset=nil
        pauses.append((start..<max(start,min(cut,signalEnd)),cut))
        if pauses.count>32 {pauses.removeFirst()}
    }
    func needsLeadingSamples(from start:Int,since oldest:Int)->Bool {
        onset==start || pauses.contains{!$0.voice.isEmpty && $0.voice.lowerBound==start && $0.voice.upperBound>oldest}
    }
    /// Only the quiet end of a closed, whole pause can complete a short
    /// speaker clip. A provisional or partial result cannot borrow context.
    func quietTail(after voice:Range<Int>,end:Int) -> Range<Int>? {
        guard voice.count>=VoiceExcerpt.minimumVoicedBlocks*320,
              voice.count<VoiceExcerpt.minimumSamples,
              let pause=pauses.first(where:{$0.cut>=voice.upperBound}),
              pause.voice==voice else {return nil}
        let stop=voice.lowerBound+VoiceExcerpt.minimumSamples
        guard stop<=min(end,pause.cut) else {return nil}
        return voice.upperBound..<stop
    }
    func completePhrase(_ range:Range<Int>) -> Bool {
        pauses.contains{$0.voice==range && $0.cut>=range.upperBound}
    }
    func ranges(for span:Range<Int>,final:Bool,through:Int,end:Int) -> [Range<Int>] {
        var first=max(through,span.lowerBound)
        var last=span.upperBound
        guard first<last,last<=end else {return []}
        // Never reuse a previous pause, even if its transcript was rejected.
        if let prior=pauses.last(where:{$0.cut<last}) {
            guard prior.voice.isEmpty || first>=prior.voice.upperBound else {return []}
            first=max(first,prior.cut)
        }
        if let pause=pauses.first(where:{$0.cut>=last}) {
            let voice=pause.voice
            guard !voice.isEmpty,voice.overlaps(first..<last) else {return []}
            // Trim decoder padding. Restore clipped word edges only on a
            // final in this pause, never a distant lead-in or a noisy tail.
            let margin=final ? VoiceExcerpt.rate*2/5 : 0
            if first<=voice.lowerBound+margin {first=max(through,voice.lowerBound)}
            if last>=voice.upperBound-margin {last=voice.upperBound}
        } else if let onset {
            first=max(first,onset)
            if let measured,measured.end==end {last=min(last,measured.signal)}
        }
        guard first<last else {return []}
        // The speaker model compares the beginning and end independently.
        // Give it both ends of a long turn within the same ten-second budget.
        if last-first>VoiceExcerpt.maximum {
            let side=VoiceExcerpt.maximum/2
            return [first..<first+side,last-side..<last]
        }
        return [first..<last]
    }
}

/// A bounded, in-memory window indexed by the recognizer's sample clock.
/// A final closes its own range, even if a later utterance is already here.
struct CaptionAudio {
    private let capacity=VoiceExcerpt.rate*14
    private var samples=[Int16](repeating:0,count:VoiceExcerpt.rate*14)
    var speech=CaptionSpeech()
    private var leading:(start:Int,values:[Int16])?
    private(set) var end=0
    private(set) var through=0
    mutating func retireSpeech(through sample:Int) {
        through=max(through,sample)
        speech=CaptionSpeech()
        leading=nil
    }
    mutating func append(_ input:[Int16]) {
        for value in input {
            samples[end % capacity]=value
            end+=1
        }
        // Only a long, confirmed turn needs a copy before the ring wraps.
        // Never use this for decoding, or for a different turn.
        if let leading,!speech.needsLeadingSamples(from:leading.start,since:end-capacity) {self.leading=nil}
        if let start=speech.onset,start>=max(through,end-capacity),
           end-start>VoiceExcerpt.maximum,leading?.start != start {
            leading=(start,(start..<start+VoiceExcerpt.maximum/2).map{samples[$0 % capacity]})
        }
    }
    func pcm(_ span:Range<Int>) -> Data? {
        guard !span.isEmpty,span.lowerBound>=max(0,through,end-capacity),span.upperBound<=end else {return nil}
        let a=span.lowerBound%capacity
        let first=min(span.count,capacity-a)
        var result=Data(capacity:span.count*2)
        samples.withUnsafeBytes { bytes in
            result.append(contentsOf:bytes[a*2..<(a+first)*2])
            if first<span.count {result.append(contentsOf:bytes.prefix((span.count-first)*2))}
        }
        return result
    }
    func quietest(in span:Range<Int>)->Int {
        let block=320
        guard span.count>block,span.lowerBound>=max(end-capacity,through),span.upperBound<=end else {return span.upperBound}
        var least=Int.max,cut=span.upperBound
        for i in stride(from:span.lowerBound,through:span.upperBound-block,by:block) {
            var energy=0
            for j in i..<(i+block) {energy+=abs(Int(samples[j%capacity]))}
            if energy<=least {least=energy;cut=i+block/2}
        }
        return cut
    }
    static func sampleRange(_ range:CMTimeRange) -> Range<Int>? {
        guard range.isValid,range.start.isNumeric,range.start >= .zero,range.end.isNumeric,range.duration > .zero else {return nil}
        let from=Int(CMTimeConvertScale(range.start,timescale:16000,method:.roundTowardZero).value)
        let to=Int(CMTimeConvertScale(range.end,timescale:16000,method:.roundAwayFromZero).value)
        guard to>from else {return nil}
        return from..<to
    }
    mutating func excerpt(_ range:CMTimeRange,final:Bool) -> VoiceExcerpt? {
        excerpt(samples:Self.sampleRange(range),final:final)
    }
    mutating func excerpt(samples span:Range<Int>?,final:Bool) -> VoiceExcerpt? {
        guard let span,span.upperBound<=end else {return nil}
        let b=span.upperBound
        guard b>through else {return nil}
        var ranges=speech.ranges(for:span,final:final,through:through,end:end)
        // Check the VAD's original range before adding the encoder's quiet tail.
        let complete=final && ranges.count==1 && speech.completePhrase(ranges[0])
        // The encoder needs 300 ms of real input. Preserve only quiet margin
        // below the voice detector's floor, and never change the match score
        // thresholds or the minimum amount of actual speech.
        if final,ranges.count==1,let voice=ranges.first,voice.lowerBound>=end-capacity,
           let margin=speech.quietTail(after:voice,end:end) {
            let quiet=stride(from:margin.lowerBound,to:margin.upperBound,by:160).allSatisfy { start in
                let block=start..<min(start+160,margin.upperBound)
                var energy=0
                for index in block {
                    let value=Int(samples[index % capacity])
                    energy+=value*value
                }
                return energy<=block.count*32*32
            }
            if quiet {ranges=[voice.lowerBound..<margin.upperBound]}
        }
        defer {
            if final {
                let retired=max(b,ranges.last?.upperBound ?? b)
                for index in max(through,end-capacity)..<max(end-capacity,retired) {samples[index % capacity]=0}
                through=retired
                if let leading,leading.start<through {self.leading=nil}
            }
        }
        guard !ranges.isEmpty else {return nil}
        var input=[Float]()
        input.reserveCapacity(ranges.reduce(0){$0+$1.count})
        for range in ranges {
            if range.lowerBound>=end-capacity {
                for index in range {input.append(Float(samples[index % capacity])/32768)}
            } else {
                guard ranges.count==2,range==ranges.first,let leading,
                      leading.start==range.lowerBound,leading.values.count==range.count else {return nil}
                for value in leading.values {input.append(Float(value)/32768)}
            }
        }
        if complete {
            return VoiceExcerpt.committedSpeech(input)
        }
        return VoiceExcerpt(input)
    }
}

/// Apple can finalize part of a sentence without a pause. Keep those
/// committed ranges separate from the replaceable, provisional suffix.
struct DictationTurn {
    struct Segment {
        let words:String
        let samples:Range<Int>
    }
    struct Delivery {
        // A single result can retire an earlier turn and then miss its own
        // cut. Preserve both outcomes in acoustic order, before any preview.
        enum Event { case final(Segment), missing(Int), skippedPreview(Int) }
        var events=[Event]()
        var preview:Segment?
        var committed:[Segment] {
            events.compactMap { event in
                if case .final(let segment)=event {return segment}
                return nil
            }
        }
    }
    private var pending:Segment?
    // Some native ranges end just before the last voiced detector window.
    private static let tolerance=VoiceExcerpt.rate/10
    // Apple may preview the next turn before returning this turn's first
    // final. Keep one replaceable hypothesis per outstanding acoustic cut.
    private struct Cut {
        let onset:Int?
        let voice:Int
        let end:Int
        var preview:Segment?

        func hasUnfinishedPreview(after through:Int)->Bool {
            guard let onset,onset>=through,onset<voice,let preview else {return false}
            return preview.samples.overlaps(onset..<voice)
        }
    }
    private var cuts=[Cut]()
    private var openPreview:Segment?
    private(set) var through=0
    private var overrun:Range<Int>?
    private var waitingSince:ContinuousClock.Instant?

    init(through sample:Int = 0) {through=sample}

    mutating func discardNoise(_ samples:Range<Int>) {
        // Apple may already have committed a prefix inside a short onset.
        // Never join that prefix to another turn or recover it on a timer.
        if let pending,pending.samples.overlaps(samples) {_=take()}
        if let openPreview,openPreview.samples.overlaps(samples) {self.openPreview=nil}
    }

    private subscript(previewAt start:Int) -> Segment? {
        get {
            if let cut=cuts.first(where:{$0.end>start}) {return cut.preview}
            return openPreview
        }
        set {
            if let i=cuts.firstIndex(where:{$0.end>start}) {cuts[i].preview=newValue}
            else {openPreview=newValue}
        }
    }

    // Apple revises case, spacing and sentence punctuation as it trims
    // trailing silence. Keep internal punctuation, symbols and repeats.
    private static func wording(_ text:String)->String {
        var words=text.split(whereSeparator:\.isWhitespace).joined(separator:" ").lowercased()
        while let last=words.last,".?!…,。！？".contains(last) {words.removeLast()}
        return words
    }
    private func hasUnresolvedTail(_ segment:Segment,drainedThrough:Int?=nil)->Bool {
        let end=segment.samples.upperBound
        guard let preview=self[previewAt:segment.samples.lowerBound],
              preview.samples.upperBound>end else {return false}
        // A larger timing change needs a confirmed boundary. A later
        // drain must never expand a previous pause into the next turn.
        let limit=cuts.first(where:{$0.end>=end})?.end ?? drainedThrough ?? (end+Self.tolerance)
        return preview.samples.lowerBound != segment.samples.lowerBound ||
            preview.samples.upperBound>limit || Self.wording(preview.words) != Self.wording(segment.words)
    }

    mutating func pause(signalEnd:Int,through end:Int,onset:Int?=nil,expired:(Int)->Void = {_ in}) -> Segment? {
        let delivery=pauseDelivery(signalEnd:signalEnd,through:end,onset:onset)
        for case .missing(let cut) in delivery.events {expired(cut)}
        return delivery.committed.first
    }
    mutating func pauseDelivery(signalEnd:Int,through end:Int,onset:Int?) -> Delivery {
        var delivery=Delivery()
        cuts.append(Cut(onset:onset,voice:signalEnd,end:end,preview:openPreview))
        openPreview=nil
        if cuts.count>32 {
            // Never reassess a prefix against the next turn's draft after
            // its own timing and correction evidence have aged out.
            let oldest=cuts[0]
            if let pending,pending.samples.upperBound<=oldest.end {
                _=take()
                delivery.events.append(.missing(oldest.end))
            } else if oldest.hasUnfinishedPreview(after:through) {
                // This is the last pause where the session still knows the
                // owner. Apply the same clause and hold rules as a later final.
                delivery.events.append(.skippedPreview(oldest.end))
            }
            through=max(through,oldest.end)
            cuts.removeFirst()
        }
        if let pending,pending.samples.upperBound+Self.tolerance>=signalEnd,
           let segment=finished(through:end) {delivery.events.append(.final(segment))}
        return delivery
    }
    // A noisy tail may extend past the last recognized word. Once the
    // analyzer has drained this pause, do not strand an earlier final.
    mutating func finished(through end:Int) -> Segment? {
        guard let pending,pending.samples.upperBound<=end,
              !hasUnresolvedTail(pending,drainedThrough:end) else {return nil}
        return take()
    }
    // Continuous noise may conceal every acoustic endpoint. Require both
    // clocks to advance, so one burst of buffered audio can't fire a task.
    mutating func recoverFinal(through end:Int,at now:ContinuousClock.Instant = .now) -> Segment? {
        guard let waitingSince,waitingSince.duration(to:now) >= .seconds(2),
              end-through>=VoiceExcerpt.rate*2,let pending,!hasUnresolvedTail(pending) else {return nil}
        return take()
    }
    private mutating func take() -> Segment? {
        if let pending {self[previewAt:pending.samples.lowerBound]=nil}
        defer {pending=nil;waitingSince=nil}
        return pending
    }
    // A pause drain can race a queued correction. Only a later turn or the
    // end of the result stream makes it safe to retire an unresolved prefix.
    mutating func retire(through end:Int) -> Delivery {
        guard let pending,pending.samples.upperBound<=end else {return Delivery()}
        // The detector may already have queued several pauses. The missing
        // result belongs to the first cut containing this final.
        let cut=cuts.first(where:{$0.end>=pending.samples.upperBound && $0.end<=end})?.end ?? end
        if let complete=finished(through:cut) {return Delivery(events:[.final(complete)])}
        _=take()
        through=cut
        return Delivery(events:[.missing(cut)])
    }
    // Only key-up owns the whole recording. Apple can finish the first
    // phrase and leave a later correction with just a provisional result.
    mutating func finishHeld(through end:Int,openStart:Int?) -> Delivery {
        var result=retire(through:end)
        guard through>0,through<end else {return result}
        // A replay or a draft in silence cannot invalidate a complete hold.
        func unresolved(_ draft:Segment?,from start:Int?,to last:Int)->Bool {
            guard let start,start>=through,start<last,let draft else {return false}
            return draft.samples.overlaps(start..<last)
        }
        if let missed=cuts.first(where:{$0.end<=end && $0.hasUnfinishedPreview(after:through)}) {
            result.events.append(.missing(missed.end))
        } else if unresolved(openPreview,from:openStart,to:end) {
            result.events.append(.missing(end))
        }
        through=end
        return result
    }
    mutating func receive(_ words:String,samples:Range<Int>,final:Bool,
                          inSpeech:(String,Int)->Bool) -> Delivery {
        var end=samples.upperBound
        var result=Delivery()
        guard end>through else {return result}
        // A replay of a clipped final is still old. A new range starting
        // at the cut (even with the same words or an earlier end) is not.
        if let overrun,samples.lowerBound<overrun.lowerBound,end<=overrun.upperBound {return result}
        // A newer preview may already have retired a missing correction.
        if let retired=cuts.last(where:{$0.end==through}),samples.lowerBound<retired.voice {return result}
        var start=max(through,samples.lowerBound)
        if let cut=cuts.first(where:{$0.end>start}),end>cut.end,start>=cut.voice {
            start=cut.end // leading silence belongs to neither speaker
        }
        // A later preview can retire a known prefix, but cannot consume
        // a pause still waiting for its first final. Apple finals advance
        // in sample order even when provisional results run ahead.
        if let cut=cuts.last(where:{$0.end<=start}) {
            result=retire(through:cut.end)
        }
        if final {
            // Only a later committed range proves Apple skipped a whole
            // voiced pause. A newer preview can still precede its final.
            if let missed=cuts.first(where:{$0.end<=start && $0.hasUnfinishedPreview(after:through)}) {
                result.events.append(.skippedPreview(missed.end))
            }
            cuts.removeAll{$0.end<=start}
        }
        let origin=pending?.samples.lowerBound ?? start
        let owner=cuts.first(where:{$0.end>origin})
        if let cut=owner,end>cut.end {
            // Keep drafts and finals on the same clock. Accept only brief
            // decoder padding that stops before the next known words.
            if final {overrun=cut.voice..<end}
            let nextStart=self[previewAt:cut.end]?.samples.lowerBound ?? Int.max
            if end-cut.end<=Self.tolerance,end<=nextStart {
                end=cut.end
            } else if final {
                // No safe word boundary. Retire only the affected pause.
                _=take()
                self[previewAt:origin]=nil
                through=cut.end
                result.events.append(.missing(cut.end))
                return result
            }
        }
        let preview=self[previewAt:origin]
        // An older provisional result can protect its own correction but
        // must not replace a newer turn's display or interruption hold.
        let newer=owner.map { cut in
            samples.upperBound>cut.end || openPreview != nil || cuts.contains{$0.end>cut.end && $0.preview != nil}
        } ?? false
        // A delayed draft cannot erase a longer, unresolved correction.
        // Finals can still revise its range and wording.
        if !final,let preview,preview.samples.upperBound>end {return result}
        // An interruption can hold work on preview, but only its final
        // may displace the pending request or publish the control.
        if final || pending != nil {
            let tail=SpokenInstruction(words)
            let plan=tail.plan
            let control=plan == .cancel || plan == .clear || plan == .end || plan == .pause
            let literal=control && (pending.map {
                SpeechPhrase.literalControl(after:$0.words,tail:tail,gap:start-$0.samples.upperBound)
            } ?? false)
            if control && !literal {
                let interrupt=Segment(words:words,samples:start..<end)
                if !newer {_=inSpeech(words,end)}
                if !final {
                    self[previewAt:origin]=interrupt
                    if !newer {result.preview=interrupt}
                    return result
                }
                self[previewAt:origin]=nil
                through=end
                _=take()
                result.events.append(.final(interrupt))
                return result
            }
        }
        let prefix=pending.map{$0.words+" "} ?? ""
        // Timed runs were already trimmed in CaptionBoundary. Never remove
        // a repeated word from two distinct, non-overlapping audio ranges.
        // Keep one byte beyond the intent limit so an oversized turn is
        // rejected whole. Never execute a truncated command.
        let joined=prefix+words
        let bounded=joined.utf8.count>8192 ? String(decoding:joined.utf8.prefix(8193),as:UTF8.self) : joined
        let segment=Segment(words:bounded,samples:origin..<end)
        let active = !newer && inSpeech(segment.words,end)
        if !final {
            self[previewAt:origin]=segment
            if !newer {result.preview=segment}
            return result
        }
        let unresolved=hasUnresolvedTail(segment)
        if !unresolved {self[previewAt:origin]=nil}
        through=end
        pending=segment
        let cut=cuts.first(where:{$0.end>=end})
        // The pause can arrive first. It must not bypass the same unresolved
        // correction check used by finished(through:).
        let waiting=unresolved || (cut.map{end+Self.tolerance<$0.voice} ?? active)
        if waiting {
            waitingSince = .now
            if !newer {result.preview=segment}
        } else if let complete=take() {result.events.append(.final(complete))}
        return result
    }
}

/// A provisional caption can never invoke a desktop action.
/// Each session uses one recognizer. All recognizers share the same 16 kHz timeline.
@MainActor final class VoiceCaption {
    private let stream = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy:.bufferingOldest(512))
    private var worker:Task<Void,Error>?
    private var analyzer:SpeechAnalyzer?
    private var deferredPause:Int?
    private var resampler=VoiceResampler()
    private var audio=CaptionAudio()
    private var nextSample:Int64 {Int64(audio.end)}
    private var boundary = CaptionBoundary()
    private var turn=DictationTurn()
    // Retain only whether the previous Apple final needed a continuation.
    private var appleCompletion:SpeechPhrase.Completion?
    private var skippedHeldPhrase=false
    var inSpeech:(String,Int)->Bool = {_,_ in false}
    var emptyPreview:(Int)->Void = {_ in}
    let locale:Locale
    struct Hosted {
        let profile:UUID
        let allowed:@MainActor ()->Bool
    }
    private var local:LocalCaptionStream?
    var localProgress:(loading:Bool,parts:Int,retries:Int) {
        (state == .preparing && local != nil,local?.completedParts ?? 0,local?.retryRevision ?? 0)
    }
    private let cloud:CloudLiveCaption?
    let hosted:Hosted?
    let engine:LocalSpeechEngine
    private(set) var selectedRecognition:Recognition?
    var recognitionTitle:String {
        if hosted != nil {return "GPT Live"}
        if local != nil || engine == .parakeet {return "Parakeet v3"}
        return selectedRecognition?.title ?? "Apple recognition"
    }
    private(set) var failureReason="Apple recognition stopped. Check the language in Settings › Voice."
    init(locale:Locale = .current,hosted:Hosted?=nil,engine:LocalSpeechEngine?=nil,
         injected:LocalCaptionStream?=nil,injectedLive:CloudLiveCaption.Factory?=nil) {
        self.locale=locale
        self.hosted=hosted
        self.engine=engine ?? LocalSpeechEngine.current(locale)
        cloud=hosted.map { host in
            if let injectedLive {return CloudLiveCaption(allowed:host.allowed,make:injectedLive)}
            return CloudLiveCaption(profile:host.profile,allowed:host.allowed)
        }
        local = hosted == nil ? injected:nil
    }
    func beganSpeech(at sample:Int) {
        audio.speech.begin(sample)
        local?.begin(sample)
        cloud?.begin(sample)
    }
    func discardNoise(through end:Int) {
        let onset=audio.speech.onset
        audio.speech.close(signalEnd:0,through:end)
        if let local {local.discard(through:end);return}
        if let cloud {cloud.discard(through:end);return}
        guard let onset,onset<end else {return}
        turn.discardNoise(onset..<end)
        boundary.discardNoise(onset..<end)
    }
    // Unlike a noise decision, Stop retires every uncommitted fragment.
    // Keep the decoder and its absolute sample clock running.
    func retireSpeech(through sample:Int) {
        resampler=VoiceResampler()
        audio.retireSpeech(through:sample)
        if let local {local.retireSpeech(through:sample);return}
        if let cloud {cloud.retireSpeech(through:sample);return}
        deferredPause=nil
        turn=DictationTurn(through:sample)
        appleCompletion=nil
        skippedHeldPhrase=false
        boundary.retireSpeech(through:sample)
    }
    private func receiveRecognized(_ text:String,_ final:Bool,_ excerpt:VoiceExcerpt?,_ end:Int) {
        guard state == .ready,attached else {return}
        if !final && !inSpeech(text,end) {return}
        update(text,final,excerpt,end)
    }
    struct Recognition:Equatable,Sendable {
        enum Model:Sendable {case dictation,speech}
        let model:Model
        let locale:Locale
        var modelLabel:String {model == .dictation ? "Apple Dictation" : "Apple Speech"}
        var localeLabel:String {
            Locale.current.localizedString(forIdentifier:locale.identifier) ?? locale.identifier
        }
        var title:String {modelLabel+" · "+localeLabel}
        func changesLanguage(from requested:Locale)->Bool {
            requested.language.languageCode != locale.language.languageCode
        }
        func summary(for requested:Locale)->String {
            guard changesLanguage(from:requested) else {return title+" · On this Mac"}
            let name=Locale.current.localizedString(forIdentifier:requested.identifier) ?? requested.identifier
            return "Requested "+name+". This Mac will use "+title+" instead."
        }
    }
    nonisolated static func selectRecognition(locale:Locale,dictation:[Locale],speech:[Locale],
                                dictationMatch:Locale?,speechMatch:Locale?) -> Recognition? {
        let choices=dictation.map{Recognition(model:.dictation,locale:$0)} +
                    speech.map{Recognition(model:.speech,locale:$0)}
        // Region overrides (en_US@rg=inzzzz) live on Locale, not Language.
        // Compare across both installed models before considering equivalents.
        func matches(_ a:Locale,_ b:Locale) -> Bool {
            a.language.languageCode == b.language.languageCode &&
                a.region == b.region && a.language.script == b.language.script
        }
        if let match=choices.first(where:{matches($0.locale,locale)}) {return match}
        if let dictationMatch,let installed=dictation.first(where:{matches($0,dictationMatch)}) {
            return Recognition(model:.dictation,locale:installed)
        }
        if let speechMatch,let installed=speech.first(where:{matches($0,speechMatch)}) {
            return Recognition(model:.speech,locale:installed)
        }
        if locale.region?.identifier=="IN",let india=choices.first(where:{matches($0.locale,Locale(identifier:"en_IN"))}) {return india}
        return choices.first{$0.locale.language.languageCode?.identifier=="en"}
    }
    nonisolated static func installedRecognition(locale:Locale = .current) async -> Recognition? {
        let dictation=await DictationTranscriber.installedLocales
        let speech=await SpeechTranscriber.installedLocales
        return await installedRecognition(locale:locale,dictation:dictation,speech:speech)
    }
    nonisolated static func installedRecognition(locale:Locale,dictation:[Locale],speech:[Locale]) async -> Recognition? {
        return await selectRecognition(locale:locale,dictation:dictation,speech:speech,
            dictationMatch:DictationTranscriber.supportedLocale(equivalentTo:locale),
            speechMatch:SpeechTranscriber.supportedLocale(equivalentTo:locale))
    }
    var ready:()->Void = {}
    var failed:()->Void = {}
    var empty:(Int)->Void = {_ in}
    // Apple can lose a later segment of a pause that already produced words.
    // A listener that only needs a generic miss can still use empty.
    var appleMissing:((Int)->Void)?
    var update:(String,Bool,VoiceExcerpt?,Int?)->Void = {_,_,_,_ in}
    private static let format = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false)
    private enum State {case cold, preparing, ready, failed, stopped}
    private var state:State = .cold
    private var finishingHeld=false
    private var attached=false
    #if DEBUG || CLOUDY_ACOUSTIC_CHECK
    // A prewarmed decoder can signal ready synchronously during attach.
    var listeningReady:Bool {attached && state == .ready}
    #endif
    private func becameReady() {
        guard state == .preparing else {return}
        state = .ready
        if let end=deferredPause {deferredPause=nil;finalize(through:end)}
        MicTrace.shared.event("decoder_prepared")
        if attached {ready()}
    }
    private func unavailable() {
        guard state != .stopped else {return}
        state = .failed
        if attached {failed()}
    }
    func start() {
        guard !attached else {return}
        attached=true
        switch state {
        case .cold:prepare()
        case .ready:ready()
        case .failed:failed()
        case .preparing,.stopped:break
        }
    }
    /// Only after the user asks to listen. The recognizer can load while
    /// Core Audio configures the device. It has no audio source of its own.
    func prepare() {
        guard state == .cold else {return}
        state = .preparing
        if hosted==nil,engine == .parakeet,local==nil {local=SpeechStandby.shared.open()}
        if let local {
            failureReason="Local recognition stopped. Check the model in Settings › Voice or choose Apple Speech."
            local.ready={ [weak self] in self?.becameReady() }
            local.failure={ [weak self] in self?.unavailable() }
            local.emptyPreview={ [weak self] end in
                guard let self,state == .ready,attached else {return}
                emptyPreview(end)
            }
            local.empty={ [weak self] end in
                guard let self,state == .ready,attached else {return}
                empty(end)
            }
            local.output={ [weak self] in self?.receiveRecognized($0,$1,$2,$3) }
            local.prepare()
            return
        }
        if let cloud {
            cloud.failure={ [weak self] reason in self?.failureReason=reason;self?.unavailable() }
            cloud.empty={ [weak self] end in
                guard let self,state == .ready,attached else {return}
                empty(end)
            }
            cloud.output={ [weak self] in self?.receiveRecognized($0,$1,$2,$3) }
            becameReady()
            return
        }
        let inputs = stream.stream
        let requested=locale
        worker = Task { [weak self] in
            guard let format = Self.format else {self?.unavailable();return}
            // A live session can last hours. Use the installed progressive
            // long dictation preset, with our sample-aligned pause endpoint
            // for short commands. Only one decoder consumes the mic.
            let selected=await Self.installedRecognition(locale:requested)
            guard !Task.isCancelled else {return}
            guard let selected else {
                self?.failureReason="No matching Apple speech model. Choose an installed language in Settings › Voice or install one in macOS."
                self?.unavailable()
                return
            }
            self?.selectedRecognition=selected
            self?.failureReason=selected.title+" stopped. Check the language in Settings › Voice."
            do {
                if selected.model == .dictation {
                    var preset = DictationTranscriber.Preset.progressiveLongDictation
                    preset.attributeOptions.insert(.audioTimeRange)
                    let t = DictationTranscriber(locale:selected.locale,preset:preset)
                    let a = SpeechAnalyzer(modules:[t])
                    self?.analyzer = a
                    try await a.prepareToAnalyze(in:format)
                    try Task.checkCancellation()
                    try await a.start(inputSequence:inputs)
                    MicTrace.shared.event("long_dictation_ready")
                    self?.becameReady()
                    for try await result in t.results {
                        guard !Task.isCancelled else {break}
                        self?.emit(result.text,range:result.range,final:result.isFinal)
                    }
                } else {
                    var preset = SpeechTranscriber.Preset.progressiveTranscription
                    preset.attributeOptions.insert(.audioTimeRange)
                    let t = SpeechTranscriber(locale:selected.locale,preset:preset)
                    let a = SpeechAnalyzer(modules:[t])
                    self?.analyzer = a
                    try await a.prepareToAnalyze(in:format)
                    try Task.checkCancellation()
                    try await a.start(inputSequence:inputs)
                    MicTrace.shared.event("continuous_speech_ready")
                    self?.becameReady()
                    for try await result in t.results {
                        guard !Task.isCancelled else {break}
                        self?.emit(result.text,range:result.range,final:result.isFinal)
                    }
                }
            } catch {
                guard !Task.isCancelled else {return}
                MicTrace.shared.event("dictation_error",(error as NSError).code)
                // Key-up owns terminal delivery. A successful analyzer flush
                // cannot make a failed result stream a complete instruction.
                if self?.finishingHeld == true {throw error}
            }
            if !Task.isCancelled,self?.finishingHeld != true {self?.unavailable()}
        }
    }
    // A missing outer range or trailing decoder padding can hide useful
    // word times. Recover only a fully timed phrase on the submitted clock.
    // Reserve the untimed path for results with no timing evidence at all.
    private func appleRange(_ text:AttributedString,_ range:CMTimeRange) -> CMTimeRange? {
        if let span=CaptionAudio.sampleRange(range) {
            if span.upperBound<=audio.end {return range}
            guard span.lowerBound<audio.end else {return nil}
        }
        var first:CMTime?,last=CMTime.zero
        var untimed=false
        for run in text.runs {
            guard text[run.range].characters.contains(where:{$0.isLetter || $0.isNumber}) else {continue}
            guard let time=run.audioTimeRange else {untimed=true;continue}
            guard let span=CaptionAudio.sampleRange(time),span.upperBound<=audio.end,
                  time.start >= (first ?? .zero) else {return nil}
            if first==nil {first=time.start}
            last=max(last,time.end)
        }
        guard let first else {
            return !range.isValid || range.duration == .zero ? .invalid : nil
        }
        guard !untimed else {return nil}
        return CMTimeRange(start:first,end:last)
    }
    func emit(_ text:AttributedString,range:CMTimeRange,final:Bool) {
        guard state != .stopped,state != .failed,!Task.isCancelled,
              let range=appleRange(text,range),
              let words=boundary.portion(text,range:range,final:final) else {return}
        let span=CaptionAudio.sampleRange(range)
        guard let span else {
            appleWords(words,final:final,excerpt:nil,end:nil)
            return
        }
        let start=boundary.retainedStart.flatMap{span.contains($0) ? $0:nil} ?? span.lowerBound
        let result=turn.receive(words,samples:start..<span.upperBound,final:final,inSpeech:inSpeech)
        if final,turn.through<span.upperBound {boundary.limitFinal(to:turn.through)}
        publishApple(result)
    }
    func publishApple(_ result:DictationTurn.Delivery) {
        // A callback can synchronously stop or replace this decoder.
        for event in result.events {
            guard state != .stopped,!Task.isCancelled else {return}
            switch event {
            case .final(let segment):publish(segment,final:true)
            case .missing(let end):
                appleCompletion=nil
                (appleMissing ?? empty)(end)
            case .skippedPreview(let end):
                // A hold can lose its opening qualifier before the first
                // final. Only an open hands-free clause needs a live miss.
                skippedHeldPhrase=true
                let previous=appleCompletion
                appleCompletion=nil
                if previous == .needsMore {(appleMissing ?? empty)(end)}
            }
        }
        if let preview=result.preview,state != .stopped,!Task.isCancelled {
            publish(preview,final:false)
        }
    }
    private func publish(_ segment:DictationTurn.Segment,final:Bool) {
        let excerpt=audio.excerpt(samples:segment.samples,final:final)
        appleWords(segment.words,final:final,excerpt:excerpt,end:segment.samples.upperBound)
    }
    private func appleWords(_ words:String,final:Bool,excerpt:VoiceExcerpt?,end:Int?) {
        if final {appleCompletion=SpeechPhrase.completion(words,plan:SpokenInstruction(words).plan)}
        update(words,final,excerpt,end)
    }
    func feed(_ bytes:Data,rate:UInt32) -> Range<Int> {
        let first=audio.end
        let input=resampler.convert(bytes,rate:rate)
        if cloud != nil || local != nil {
            audio.append(input)
            return first..<audio.end
        }
        guard !input.isEmpty,let format=Self.format,
              let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(input.count)),
              let dst=block.int16ChannelData?[0] else {return first..<first}
        input.withUnsafeBufferPointer {p in
            if let base=p.baseAddress {dst.update(from:base,count:input.count)}
        }
        block.frameLength=AVAudioFrameCount(input.count)
        let start=CMTime(value:nextSample,timescale:16000)
        audio.append(input)
        guard case .enqueued=stream.continuation.yield(AnalyzerInput(buffer:block,bufferStartTime:start)) else {
            unavailable()
            return first..<first
        }
        return first..<audio.end
    }
    func recoverFinal(signalEnd:Int=0) {
        audio.speech.observe(signalEnd:signalEnd,through:audio.end)
        if let local {local.advance(&audio,signalEnd:signalEnd);return}
        if let cloud {cloud.advance(&audio,signalEnd:signalEnd);return}
        if let segment=turn.recoverFinal(through:audio.end) {publish(segment,final:true)}
    }
    // On key-up there will be no silence packets. Flush through the last
    // submitted sample and wait for the same result stream as hands-free.
    func releaseKey() async throws {
        while state == .preparing {try await Task.sleep(for:.milliseconds(15))}
        try Task.checkCancellation()
        guard state == .ready else {throw CancellationError()}
        // release can close the measured interval itself. Snapshot ownership
        // first so an already sealed or discarded turn is only drained.
        let openStart=audio.speech.onset
        let signalEnd=audio.speech.release(through:audio.end) ?? audio.end
        if local != nil || cloud != nil {
            // Parakeet can reuse a padded result for the same voiced interval.
            // The committed range still ends at the last drained sample.
            if openStart != nil {finalizePause(signalEnd:local != nil ? signalEnd:audio.end)}
            try await local?.drain()
            try await cloud?.drain()
            return
        }
        guard let analyzer,let worker else {throw CancellationError()}
        let end=audio.end
        guard end>0 else {return}
        finishingHeld=true
        stream.continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        try await worker.value
        guard state == .ready,!Task.isCancelled else {throw CancellationError()}
        guard retireApple(through:end,openStart:openStart) else {throw ComposerFailure.noSpeech}
    }
    func finishHeldWorker() {
        guard state == .ready else {return}
        local?.finishHeld()
    }
    // All words in one physical hold form one instruction, even if the
    // first segment could stand alone in hands-free mode. A gap already
    // behind the final cursor cannot be reported as a new empty caption.
    @discardableResult func retireApple(through end:Int,openStart:Int?=nil) -> Bool {
        publishApple(turn.finishHeld(through:end,openStart:openStart ?? audio.speech.onset))
        return !skippedHeldPhrase
    }
    // Key-up drains buffered pauses on the same sample clock as live input.
    // Apple needs the cuts for attribution, but finishes its analyzer once.
    func recordPause(signalEnd:Int) {
        let onset=audio.speech.onset
        audio.speech.close(signalEnd:signalEnd,through:audio.end)
        if let local {local.advance(&audio,signalEnd:signalEnd,final:true);return}
        if let cloud {cloud.advance(&audio,signalEnd:signalEnd,final:true);return}
        let delivery=turn.pauseDelivery(signalEnd:signalEnd,through:audio.end,onset:onset)
        publishApple(delivery)
    }
    func finalizePause(signalEnd:Int) {
        recordPause(signalEnd:signalEnd)
        guard local==nil,cloud==nil else {return}
        if state == .preparing {deferredPause=audio.end;return}
        finalize(through:audio.end)
    }
    private func finalize(through end:Int) {
        guard let analyzer,end>0 else {return}
        // Pin the end to the last submitted sample of THIS pause, even
        // if recognition is behind or more speech arrives before the hop.
        let last=CMTime(value:Int64(end)-1,timescale:16000)
        Task { [weak self] in
            do {
                try await analyzer.finalize(through:last)
                // Give the result stream a chance to deliver its queued tail.
                await Task.yield()
                guard let self,state == .ready,!finishingHeld,let segment=turn.finished(through:end) else {return}
                publish(segment,final:true)
            } catch {if !Task.isCancelled {MicTrace.shared.event("dictation_finalize_error")}}
        }
    }
    func stop() {
        state = .stopped
        local?.stop()
        cloud?.stop()
        turn=DictationTurn()
        appleCompletion=nil
        skippedHeldPhrase=false
        boundary=CaptionBoundary()
        inSpeech={_,_ in false}
        emptyPreview={_ in}
        appleMissing=nil
        ready = {};failed = {};empty = {_ in};update = {_,_,_,_ in}
        stream.continuation.finish()
        worker?.cancel()
        worker = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        resampler=VoiceResampler()
        audio=CaptionAudio()
    }
}
