import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import AssistantCapture

// No screen or AppKit calls. A read callback gives the tests an exact
// cancellation point inside ImageIO, without hooks in the encoder.
private final class PixelSource: Sendable {
    let bytes: Data
    private let callback = Mutex<(@Sendable () -> Void)?>(nil)
    private let reads = Mutex(0)

    init(count: Int) { bytes = Data(repeating: 0x65, count: count) }

    func arm(_ action: @escaping @Sendable () -> Void) {
        callback.withLock { $0 = action }
    }
    var readCount: Int { reads.withLock { $0 } }

    private func copy(to buffer: UnsafeMutableRawPointer, offset: Int, count: Int) -> Int {
        guard offset >= 0, offset < bytes.count else { return 0 }
        let size = min(count, bytes.count - offset)
        reads.withLock { $0 += 1 }
        let action = callback.withLock { value in
            defer { value = nil }
            return value
        }
        action?()
        bytes.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), from: offset..<(offset + size))
        return size
    }

    func image(width: Int, height: Int) throws -> CGImage {
        var hooks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { context, dest, offset, count in
                guard let context else { return 0 }
                return Unmanaged<PixelSource>.fromOpaque(context).takeUnretainedValue()
                    .copy(to: dest, offset: Int(offset), count: count)
            }, releaseInfo: { context in
                if let context { Unmanaged<PixelSource>.fromOpaque(context).release() }
            })
        let context = Unmanaged.passRetained(self).toOpaque()
        guard let provider = CGDataProvider(directInfo: context, size: Int64(bytes.count), callbacks: &hooks) else {
            Unmanaged<PixelSource>.fromOpaque(context).release()
            throw FixtureFailure.image
        }
        return try makeImage(width, height, provider)
    }
}

private enum FixtureFailure: Error { case image }

private func makeImage(_ w: Int, _ h: Int, _ provider: CGDataProvider) throws -> CGImage {
    guard let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4*w,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { throw FixtureFailure.image }
    return image
}

private func pixels(_ w: Int, _ h: Int) throws -> CGImage {
    var bytes = Data(count: w * h * 4)
    bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        var seed: UInt32 = 0x4a677243
        for i in buffer.bindMemory(to: UInt32.self).indices {
            seed ^= seed << 13
            seed ^= seed >> 17
            seed ^= seed << 5
            buffer.storeBytes(of: seed, toByteOffset: i * 4, as: UInt32.self)
        }
    }
    return try makeImage(w, h, #require(CGDataProvider(data: bytes as CFData)))
}

struct CaptureJPEGTests {
    @MainActor @Test func jpegRoundTripPreservesOddDimensionsAndClampsQuality() async throws {
        let image = try pixels(319, 157)
        let encode = ScreenAttachment.encodeJPEG
        let low = try await encode(image, 320, 0)
        let high = try await encode(image, 320, 1)
        let clampedLow = try await encode(image, 320, -1)
        let clampedHigh = try await encode(image, 320, 2)
        #expect(clampedLow == low)
        #expect(clampedHigh == high)
        #expect(low.count < high.count)
        let source = try #require(CGImageSourceCreateWithData(high as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        #expect(CGImageSourceGetCount(source) == 1)
        let result = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(result.width == 319 && result.height == 157)
    }

    @Test func rejectsEitherOversizedAxisBeforeReadingPixels() async throws {
        for (w,h) in [(321, 120), (120, 321)] {
            let source = PixelSource(count: 4*w*h)
            let image = try source.image(width: w, height: h)
            let initial = source.readCount
            do {
                _ = try await ScreenAttachment.encodeJPEG(image, limit: 320, quality: 0.64)
                Issue.record("An oversized frame was accepted")
            } catch { #expect(!(error is CancellationError)) }
            #expect(source.readCount == initial)
        }
    }

    @Test func rejectsJPEGExceedingFourMiBEvenWhenDimensionsFit() async throws {
        let image = try pixels(2048, 2048)
        // Prove that the codec can encode this image and that the cap is exercised.
        let raw = NSMutableData()
        let dst = try #require(CGImageDestinationCreateWithData(raw, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        let finalized = CGImageDestinationFinalize(dst)
        #expect(finalized && raw.length > 4 * 1024 * 1024)
        do {
            _ = try await ScreenAttachment.encodeJPEG(image, limit: 2048, quality: 1)
            Issue.record("A JPEG larger than 4 MiB was accepted")
        } catch { #expect(!(error is CancellationError)) }
    }

    @MainActor @Test func cancelledBeforeEntryDoesNotReadPixels() async throws {
        let source = PixelSource(count: 480*320*4)
        let image = try source.image(width: 480, height: 320)
        let initial = source.readCount
        let job = Task { @MainActor in
            try await ScreenAttachment.encodeJPEG(image, limit: 480, quality: 0.64)
        }
        job.cancel()
        do {
            _ = try await job.value
            Issue.record("Cancelled request returned data")
        } catch is CancellationError {}
        #expect(source.readCount == initial)
    }

    @MainActor @Test func cancellingOnTheFirstImageIOReadDiscardsTheJPEG() async throws {
        let source = PixelSource(count: 480*320*4)
        let image = try source.image(width: 480, height: 320)
        let initial = source.readCount
        let job = Task { @MainActor in
            try await ScreenAttachment.encodeJPEG(image, limit: 480, quality: 0.64)
        }
        source.arm { job.cancel() }
        do {
            _ = try await job.value
            Issue.record("Cancellation during compression returned data")
        } catch is CancellationError {}
        #expect(source.readCount > initial)
        #expect(job.isCancelled)
    }

    @MainActor @Test func mainActorCanRunDuringPixelRead() async throws {
        let source = PixelSource(count: 480*320*4)
        let image = try source.image(width: 480, height: 320)
        let progressed = Mutex(false)
        source.arm {
            let ready = DispatchSemaphore(value: 0)
            Task { @MainActor in ready.signal() }
            // Bounded only to avoid hanging if encoding returns to the main actor.
            let responded = ready.wait(timeout: .now() + 2) == .success
            progressed.withLock { $0 = responded }
        }
        let jpeg = try await ScreenAttachment.encodeJPEG(image, limit: 480, quality: 0.64)
        #expect(!jpeg.isEmpty)
        #expect(progressed.withLock { $0 })
    }
}
