import Foundation

var args = Array(CommandLine.arguments.dropFirst())
var shapes = false
if let i = args.firstIndex(of: "--shapes") { shapes = true; args.remove(at: i) }
guard args.count >= 2, let data = try? Data(contentsOf: URL(fileURLWithPath: args[0])) else { print("usage: pdf2svg [--shapes] in.pdf out.svg [label]"); exit(1) }
guard let result = PDFToSVG.convert(data, label: args.count > 2 ? args[2] : nil, shapes: shapes) else { print("not a PDF"); exit(1) }
try result.svg.write(to: URL(fileURLWithPath: args[1]), atomically: true, encoding: .utf8)
print("\(args[1]): \(result.svg.utf8.count) bytes")
for (k, v) in result.notes.sorted(by: { $0.key < $1.key }) { print("  \(v) x \(k)") }
