//
//  MicrophoneCapture.swift
//  leanring-buddy
//
//  Records one microphone with AVCaptureSession and hands out PCM buffers. Unlike AVAudioEngine (one
//  audio unit for input and output, tied to the default devices), a capture session records any input
//  on its own: the Mac's microphone while the sound keeps playing in Bluetooth headphones, which then
//  stay in full quality instead of switching to call audio.
//

import AVFoundation
import CoreMedia

final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "clicky.microphone")
    private let onBuffer: (AVAudioPCMBuffer) -> Void

    /// `deviceUID` nil: the system's default input.
    init(deviceUID: String?, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        self.onBuffer = onBuffer
        super.init()
        guard let device = deviceUID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "ultraclicky", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone is available."])
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw NSError(domain: "ultraclicky", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't use \(device.localizedName)."])
        }
        session.addInput(input)
        // 16 kHz mono float: what speech recognition wants, and small.
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        session.commitConfiguration()
        deviceName = device.localizedName
    }

    private(set) var deviceName = ""

    func start() { session.startRunning() }

    func stop() {
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning { session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let description = sampleBuffer.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: buffer.mutableAudioBufferList) == noErr else { return }
        onBuffer(buffer)
    }
}
