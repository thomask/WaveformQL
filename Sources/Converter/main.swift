import Foundation

// The converter XPC service (see ConverterService). Also a command line, for testing:
//   WaveformQLConverter --convert <file> <flac|aiff|wav> [44100|48000]
// rate: resample (for 88.2/96 kHz sources) instead of a bit-exact copy.

let args = CommandLine.arguments
if args.count > 3, args[1] == "--convert" {
    guard let target = LosslessFormat(rawValue: args[3]) else {
        fputs("unknown format \(args[3])\n", stderr)
        exit(2)
    }
    do {
        print(try Converter.convert(URL(fileURLWithPath: args[2]), to: target, sampleRate: args.count > 4 ? Double(args[4]) : nil).path)
        exit(0)
    } catch {
        fputs("error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

final class Service: NSObject, NSXPCListenerDelegate, ConverterService {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ConverterService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func convert(path: String, to format: String, sampleRate: Double, reply: @escaping (String?, String?) -> Void) {
        guard let target = LosslessFormat(rawValue: format) else { return reply(nil, "Unknown format \(format)") }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let saved = try Converter.convert(URL(fileURLWithPath: path), to: target, sampleRate: sampleRate > 0 ? sampleRate : nil)
                reply(saved.lastPathComponent, nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }
}

let service = Service()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()   // never returns
