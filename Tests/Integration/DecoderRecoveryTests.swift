#if SWIFT_PACKAGE
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DesktopAssistant

@Suite(.serialized)
@MainActor struct DecoderRecoveryTests {
    // Real pipes, no worker process. The test owns only the peer's ends.
    // A separate, longer fuse breaks a regressed blocking call so the suite
    // reports the failure instead of waiting forever for its own fixture.
    @MainActor private final class Peer {
        let pipe:SpeechPipe
        private let input:Pipe,output:Pipe
        private var fuse:Task<Void,Never>?
        private enum Failure:Error {case incompleteRequest}

        init(timeout:Duration = .seconds(2),startupTimeout:Duration?=nil) throws {
            let input=Pipe(),output=Pipe()
            self.input=input
            self.output=output
            pipe=SpeechPipe(writer:input.fileHandleForWriting,reader:output.fileHandleForReading,
                            timeout:timeout,startupTimeout:startupTimeout)
            try #require(fcntl(input.fileHandleForReading.fileDescriptor,F_SETFL,O_NONBLOCK) != -1)
            try #require(fcntl(output.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1) != -1)
            fuse=Task { @MainActor [weak self] in
                do {try await Task.sleep(for:.seconds(5))} catch {return}
                guard let self else {return}
                Issue.record("The exchange did not release its own pipes")
                self.close()
            }
        }
        func close() {
            fuse?.cancel()
            pipe.stop()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
        }
        func send(_ bytes:Data) throws {
            try output.fileHandleForWriting.write(contentsOf:bytes)
        }
        func start() async throws {
            try send(Data("PAR3".utf8))
            _=try await pipe.request()
            try #require(pipe.available)
        }
        func receive(_ size:Int) async throws -> Data {
            var bytes=[UInt8](repeating:0,count:min(size,16384))
            var data=Data()
            let deadline=ContinuousClock.now.advanced(by:.seconds(2))
            while data.count<size {
                let count=min(bytes.count,size-data.count)
                let n=Darwin.read(input.fileHandleForReading.fileDescriptor,&bytes,count)
                if n>0 {data.append(contentsOf:bytes.prefix(n));continue}
                guard n<0,(errno==EAGAIN || errno==EINTR),ContinuousClock.now<deadline else {
                    throw Failure.incompleteRequest
                }
                try await Task.sleep(for:.milliseconds(2))
            }
            return data
        }
        // Consume any buffered partial write. Both EOF and EPIPE must be
        // observable even while the caller still retains the failed pipe.
        func checkClosed() async throws -> Int {
            #expect(!pipe.available)
            var bytes=[UInt8](repeating:0,count:16384),total=0
            while true {
                let n=Darwin.read(input.fileHandleForReading.fileDescriptor,&bytes,16384)
                if n>0 {total+=n;continue}
                if n<0 && errno==EINTR {continue}
                #expect(n==0)
                break
            }
            var byte:UInt8=0
            let n=Darwin.write(output.fileHandleForWriting.fileDescriptor,&byte,1)
            let error=errno
            #expect(n == -1 && error==EPIPE)
            do {
                _=try await pipe.request()
                Issue.record("Reused a broken transport")
            } catch SpeechPipe.Failure.closed {}
            return total
        }
    }

    @Test(arguments:["handshake","length","body","stdin"])
    func stalledExchangeClosesBothEnds(_ stage:String) async throws {
        let peer=try Peer(timeout:.milliseconds(180))
        defer {peer.close()}
        if stage != "handshake" {try await peer.start()}
        let pcm:Data?
        switch stage {
        case "handshake":
            pcm=nil
            try peer.send(Data("PA".utf8))
        case "length":
            pcm=Data(count:2)
            try peer.send(Data([4,0]))
        case "body":
            pcm=Data(count:2)
            try peer.send(Data([4,0,0,0,65]))
        default:
            // More than the kernel pipe capacity. A complete response is
            // waiting already, so only an unfinished write can time out.
            pcm=Data(count:512000)
            try peer.send(Data([0,0,0,0]))
        }
        let began=ContinuousClock.now
        do {
            _=try await peer.pipe.request(pcm)
            Issue.record("A partial exchange succeeded")
        } catch SpeechPipe.Failure.timeout {}
        let elapsed=began.duration(to:.now)
        #expect(elapsed >= .milliseconds(180) && elapsed < .seconds(2))
        let sent=try await peer.checkClosed()
        if stage=="stdin" {#expect(sent>0 && sent<512004)}
        else {#expect(sent == (pcm==nil ? 0:6))}
    }

    @Test(arguments:[false,true])
    func cancellationInterruptsReadOrWrite(backpressure:Bool) async throws {
        let peer=try Peer(timeout:.seconds(10))
        defer {peer.close()}
        try await peer.start()
        let count=backpressure ? 512000:2
        let pending=Task {try await peer.pipe.request(Data(count:count))}
        defer {pending.cancel()}
        _=try await peer.receive(4) // The exchange has entered the transport.
        if !backpressure {try peer.send(Data([3,0,0,0,65]))}
        let began=ContinuousClock.now
        pending.cancel()
        do {
            _=try await pending.value
            Issue.record("Cancelled exchange returned a reply")
        } catch is CancellationError {}
        #expect(began.duration(to:.now) < .seconds(1))
        _=try await peer.checkClosed()
    }

    @Test func coldStartCanTakeLongerThanThePerUtteranceWatchdog() async throws {
        let peer=try Peer(timeout:.milliseconds(90),startupTimeout:.seconds(2))
        defer {peer.close()}
        let starting=Task {try await peer.pipe.request()}
        try await Task.sleep(for:.milliseconds(240))
        try peer.send(Data("PAR3".utf8))
        _=try await starting.value
        try #require(peer.pipe.available)
        // A stalled utterance must not inherit the cold model load allowance.
        let began=ContinuousClock.now
        do {
            _=try await peer.pipe.request(Data([0,0]))
            Issue.record("Expected the hot request to time out")
        } catch SpeechPipe.Failure.timeout {}
        #expect(began.duration(to:.now)<(.seconds(1)))
        #expect(!peer.pipe.available)
    }

    @Test func fragmentedRepliesAndLargeWritesKeepTheWarmPipeAligned() async throws {
        let peer=try Peer()
        defer {peer.close()}
        try await peer.start()
        // Another checkout sends no second handshake or extra frame.
        _=try await peer.pipe.request()
        for count in [512000,2] {
            let pending=Task {try await peer.pipe.request(Data(count:count))}
            defer {pending.cancel()}
            let header=try await peer.receive(4)
            #expect(header == (count==2 ? Data([2,0,0,0]):Data([0,208,7,0])))
            let payload=try await peer.receive(count)
            #expect(payload.allSatisfy{$0==0})
            if count==2 {
                try peer.send(Data(count:4)) // A legitimate empty reply.
            } else {
                for fragment in [Data([2,0]),Data([0,0,0xc3]),Data([0xa9])] {
                    try peer.send(fragment)
                    try await Task.sleep(for:.milliseconds(5))
                }
            }
            let reply=try await pending.value
            #expect(reply == (count==2 ? "":"é"))
            #expect(peer.pipe.available)
        }
    }

    @Test func drainedSessionsShareOneHandshakeAcrossALongSampleGap() async throws {
        let peer=try Peer()
        defer {peer.close()}
        let pipe=peer.pipe
        try peer.send(Data("PAR3".utf8))
        var parks=0,shutdowns=0,words=[String]()
        for index in 0..<2 {
            let stream=LocalCaptionStream(decode:{try await pipe.request($0)},
                                          shutdown:{shutdowns+=1;pipe.stop()},park:{parks+=1})
            defer {stream.stop()}
            stream.output={text,final,_,_ in if final {words.append(text)}}
            stream.prepare()
            try await stream.drain()
            var audio=CaptionAudio()
            if index==1 {
                // Advance the active session's sample clock beyond a minute
                // without sleeping or expiring a parked standby worker.
                let second=[Int16](repeating:0,count:16000)
                for _ in 0..<65 {audio.append(second)}
            }
            stream.begin(audio.end)
            audio.append(Array(repeating:0,count:320))
            stream.advance(&audio,signalEnd:audio.end,final:true)
            let header=try await peer.receive(4)
            let size=header.withUnsafeBytes{Int(UInt32(littleEndian:$0.loadUnaligned(as:UInt32.self)))}
            try #require(size == (index==0 ? 320:6400+320)*2)
            _=try await peer.receive(size)
            try peer.send(Data([1,0,0,0,UInt8(65+index)]))
            try await stream.drain()
            stream.finishHeld()
            #expect(pipe.available)
        }
        #expect(parks==2 && shutdowns==0 && words==["A","B"])
    }

    @Test func fourthPartialReplyFailsOnceWithMoreAudioQueuedAndCannotPark() async throws {
        let peer=try Peer(timeout:.milliseconds(350))
        let pipe=peer.pipe
        var parks=0,failures=0,finals=[Int]()
        let decoder=LocalCaptionStream(decode:{try await pipe.request($0)},
                                       shutdown:{pipe.stop()},park:{parks+=1})
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        defer {caption.stop();peer.close()}
        caption.failed={failures+=1}
        caption.update={_,final,_,end in if final,let end {finals.append(end)}}
        try peer.send(Data("PAR3".utf8))
        caption.start()
        try await decoder.drain()
        func submit(_ start:Int) {
            caption.beganSpeech(at:start)
            let span=caption.feed(Data(count:640),rate:16000)
            #expect(span == start..<start+320)
            caption.finalizePause(signalEnd:span.upperBound)
        }
        for n in 0..<4 {
            submit(n*320)
            let frame=try await peer.receive(644)
            #expect(frame == Data([128,2,0,0])+Data(count:640))
            if n<3 {
                try peer.send(Data([2,0,0,0,79,75]))
                try await decoder.drain()
            } else {try peer.send(Data([2,0,0,0,79]))}
        }
        submit(1280)
        do {
            try await decoder.drain()
            Issue.record("Truncated fourth reply was accepted")
        } catch is CancellationError {}
        decoder.finishHeld()
        #expect(finals==[320,640,960])
        #expect(failures==1 && parks==0)
        let extra=try await peer.checkClosed()
        #expect(extra==0)
    }

    @Test(arguments:[false,true],[false,true])
    func discardSeparatesCompletedAndInFlightSplits(inFlight:Bool,missing:Bool) async throws {
        let calls=Mutex(0)
        let release=AsyncStream<Void>.makeStream()
        let decoder=LocalCaptionStream(decode:{ pcm in
            guard pcm != nil else {return ""}
            let index=calls.withLock{$0+=1;return $0}
            if index==1 {
                for await _ in release.stream {}
                return missing ? "":"withdrawn"
            }
            return "fresh"
        })
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        defer {release.continuation.finish();caption.stop()}
        var results=[String](),misses=[Int]()
        caption.inSpeech={_,_ in true}
        caption.update={words,final,_,_ in results.append((final ? "final ":"preview ")+words)}
        caption.empty={misses.append($0)}
        caption.start()
        try await decoder.drain()

        // Ten and a half seconds on the sample clock forces a split. The
        // detector boundaries are explicit and all samples are zero.
        caption.beganSpeech(at:0)
        let first=caption.feed(Data(count:168000*2),rate:16000)
        caption.recoverFinal(signalEnd:first.upperBound)
        let deadline=ContinuousClock.now.advanced(by:.seconds(2))
        while calls.withLock({$0})==0,ContinuousClock.now<deadline {
            try await Task.sleep(for:.milliseconds(2))
        }
        try #require(calls.withLock{$0}==1)
        if !inFlight {
            release.continuation.finish()
            try await decoder.drain()
        }
        caption.discardNoise(through:first.upperBound)
        caption.beganSpeech(at:first.upperBound)
        let fresh=caption.feed(Data(count:8000*2),rate:16000)
        caption.recoverFinal(signalEnd:fresh.upperBound)
        release.continuation.finish()
        try await decoder.drain()
        caption.finalizePause(signalEnd:fresh.upperBound)
        try await decoder.drain()
        #expect(results==["preview fresh","final fresh"])
        #expect(misses.isEmpty)
        #expect(calls.withLock{$0}==2) // The fresh final reuses its own preview.
    }

    @Test(arguments:[false,true])
    func discardingQueuedSplitPreservesEarlierSealedTurns(missing:Bool) async throws {
        let calls=Mutex(0)
        let decoder=LocalCaptionStream(decode:{ pcm in
            guard pcm != nil else {return ""}
            switch calls.withLock({$0+=1;return $0}) {
            case 1:return missing ? "":"first"
            case 2:return "tail"
            case 3:return "second"
            case 4:return "fresh"
            default:return "unexpected"
            }
        })
        defer {decoder.stop()}
        var audio=CaptionAudio(),events=[String]()
        decoder.output={words,final,_,_ in if final {events.append(words)}}
        decoder.empty={events.append("missing \($0)")}
        decoder.prepare()
        try await decoder.drain()
        func submit(_ count:Int,final:Bool) {
            decoder.begin(audio.end)
            audio.append(Array(repeating:0,count:count))
            decoder.advance(&audio,signalEnd:audio.end,final:final)
        }
        submit(168000,final:false)
        try await decoder.drain() // First turn owns a prefix or a missing part.
        // No suspension until all four cuts are queued on the same actor.
        decoder.advance(&audio,signalEnd:audio.end,final:true)
        submit(8000,final:true)
        submit(168000,final:false)
        decoder.discard(through:audio.end)
        submit(8000,final:true)
        try await decoder.drain()
        #expect(events==[missing ? "missing 168000":"first tail","second","fresh"])
        #expect(calls.withLock{$0}==4)
    }
}
#endif
