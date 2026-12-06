import Foundation

/// What the Convert buttons call: an XPC service inside the preview extension (WaveformPreview.appex/Contents/
/// XPCServices/Converter.xpc), unsandboxed so it can write next to the file. Being embedded, only the extension can
/// reach it: no URL scheme or launch rights that web pages or other apps could use.
let converterServiceName = "io.github.thomask.waveformql.converter"

@objc protocol ConverterService {
    /// `format`: flac, aiff or wav. `sampleRate`: 0 for a bit-exact copy, or 44100/48000. Replies with the new file's
    /// name, or an error message.
    func convert(path: String, to format: String, sampleRate: Double,
                 reply: @escaping (_ savedAs: String?, _ error: String?) -> Void)
}
