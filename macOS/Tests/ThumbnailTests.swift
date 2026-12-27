import QuickLookThumbnailing
import ImageIO
import Foundation

@main struct Check {
    static func main() async throws {
        let out = URL(fileURLWithPath: ".build/ql", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for path in CommandLine.arguments.dropFirst() {
            let file = URL(fileURLWithPath: path)
            let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 382, height: 382),
                                                       scale: 1, representationTypes: .thumbnail)
            request.iconMode = false
            do {
                let item = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
                let result = item.cgImage
                let name = out.appendingPathComponent(file.lastPathComponent + ".png")
                print(file.lastPathComponent,item.type.rawValue,result.width,result.height)
                if let writer = CGImageDestinationCreateWithURL(name as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(writer, result, nil)
                    if !CGImageDestinationFinalize(writer) { exit(2) }
                } else { exit(2) }
            } catch {
                print(error as NSError)
                exit(1)
            }
        }
    }
}
