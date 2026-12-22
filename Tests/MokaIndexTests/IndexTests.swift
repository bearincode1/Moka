import XCTest
@testable import MokaIndex
import MokaCore

func makeTempDir(_ name: String) -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("moka-\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
func write(_ root: URL, _ rel: String, _ text: String) {
    let u = root.appendingPathComponent(rel)
    try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? text.write(to: u, atomically: true, encoding: .utf8)
}

final class IndexTests: XCTestCase {
    var rootA: URL!, rootB: URL!, cache: URL!

    func seed(_ r: URL) {
        write(r, "app/Models/User.php", "<?php\nnamespace App\\Models;\nclass User extends Base { use Greets; public $email; const KIND = 1; public function save() {} }\n")
        write(r, "app/Models/Base.php", "<?php\nnamespace App\\Models;\nabstract class Base { public function touch() {} }\n")
        write(r, "app/Models/Greets.php", "<?php\nnamespace App\\Models;\ntrait Greets { public function greet() {} }\n")
        write(r, "app/Http/Controllers/UserController.php", """
        <?php
        namespace App\\Http\\Controllers;

        use App\\Models\\User;

        class UserController
        {
            public function index()
            {
                $u = new User();
                $this->helper();
                $u->save();
                return User::KIND;
            }

            private function helper() {}
        }
        """ + "\n")
        write(r, "app/helpers.php", "<?php\nfunction format_money($x) { return $x; }\n")
        write(r, "vendor/acme/lib/src/Thing.php", "<?php\nnamespace Acme;\nclass Thing {}\n")
        write(r, "node_modules/x/Bad.php", "<?php\nclass Bad {}\n")
        write(r, "app/UserCollection.php", "<?php\nclass UserCollection {}\n")
        write(r, "app/Uc.php", "<?php\nclass Uc {}\n")
    }

    override func setUp() {
        rootA = makeTempDir("a"); rootB = makeTempDir("b"); cache = makeTempDir("cache")
        seed(rootA); seed(rootB)
    }
    override func tearDown() {
        for u in [rootA, rootB, cache] { try? FileManager.default.removeItem(at: u!) }
    }

    func makeIndex(_ r: URL) -> SymbolIndex {
        SymbolIndex(root: r.path, cacheDirectory: cache, excludedFolders: [".git", "node_modules"])
    }

    func testBuildAndCacheSharing() async {
        let a = makeIndex(rootA)
        await a.build(progress: nil)
        var s = await a.lastBuildStats
        XCTAssertEqual(s.reused, 0); XCTAssertEqual(s.parsed, 8)
        let count = await a.fileCount
        XCTAssertEqual(count, 8) // node_modules excluded, vendor included
        let thing = await a.lookupClass("Acme\\Thing")
        XCTAssertEqual(thing.count, 1)
        let bad = await a.lookupClass("Bad")
        XCTAssertTrue(bad.isEmpty)

        let b = makeIndex(rootB)
        await b.build(progress: nil)
        s = await b.lastBuildStats
        XCTAssertEqual(s.parsed, 0); XCTAssertEqual(s.reused, 8)
        let u = await b.lookupClass("App\\Models\\User")
        XCTAssertEqual(u.first?.location.path, rootB.appendingPathComponent("app/Models/User.php").path)

        // same root rebuild uses mtime fast path
        let a2 = makeIndex(rootA)
        await a2.build(progress: nil)
        s = await a2.lastBuildStats
        XCTAssertEqual(s.parsed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("symbols-cache.plist").path))
    }

    func testSearchRanking() async {
        let a = makeIndex(rootA)
        await a.build(progress: nil)
        let exact = await a.search("User")
        XCTAssertEqual(exact.first?.qualifiedName, "App\\Models\\User")
        let hump = await a.search("UC")
        XCTAssertEqual(hump.first?.name, "Uc") // exact (case-insensitive) first
        XCTAssertTrue(hump.contains { $0.name == "UserController" })
        XCTAssertTrue(hump.contains { $0.name == "UserCollection" })
        let hump2 = await a.search("UsCon")
        XCTAssertEqual(hump2.first?.name, "UserController")
        let prefix = await a.search("use", kinds: [.class])
        XCTAssertEqual(prefix.map { $0.name }.first, "User")
        XCTAssertTrue(prefix.allSatisfy { $0.kind == .class })
        let sub = await a.search("tng")
        XCTAssertTrue(sub.contains { $0.name == "Thing" })
        let members = await a.search("User::sa")
        XCTAssertTrue(members.contains { $0.qualifiedName == "App\\Models\\User::save" })
        let fqn = await a.search("App\\Models\\Us")
        XCTAssertEqual(fqn.first?.qualifiedName, "App\\Models\\User")
        let fn = await a.search("format_money")
        XCTAssertEqual(fn.first?.kind, .function)
    }

    func testLookupMemberHierarchy() async {
        let a = makeIndex(rootA)
        await a.build(progress: nil)
        let own = await a.lookupMember(classFQN: "App\\Models\\User", member: "save")
        XCTAssertEqual(own.count, 1)
        let inherited = await a.lookupMember(classFQN: "App\\Models\\User", member: "touch")
        XCTAssertTrue(inherited.first?.location.path.hasSuffix("Base.php") ?? false)
        let trait = await a.lookupMember(classFQN: "App\\Models\\User", member: "greet")
        XCTAssertTrue(trait.first?.location.path.hasSuffix("Greets.php") ?? false)
        let prop = await a.lookupMember(classFQN: "App\\Models\\User", member: "$email")
        XCTAssertEqual(prop.first?.kind, .property)
    }

    func testDefinition() async throws {
        let a = makeIndex(rootA)
        await a.build(progress: nil)
        let p = rootA.appendingPathComponent("app/Http/Controllers/UserController.php").path
        let text = try String(contentsOfFile: p, encoding: .utf8)
        func off(_ needle: String, delta: Int = 1) -> Int {
            (text as NSString).range(of: needle).location + delta
        }
        let viaUse = await a.definition(in: text, path: p, offset: off("new User", delta: 6))
        XCTAssertTrue(viaUse.first?.path.hasSuffix("Models/User.php") ?? false)
        let useLine = await a.definition(in: text, path: p, offset: off("App\\Models\\User;", delta: 12))
        XCTAssertTrue(useLine.first?.path.hasSuffix("Models/User.php") ?? false)
        let this = await a.definition(in: text, path: p, offset: off("this->helper", delta: 8))
        XCTAssertEqual(this.first?.path, p)
        XCTAssertEqual(this.first?.range.start.line, 15)
        let konst = await a.definition(in: text, path: p, offset: off("User::KIND", delta: 8))
        XCTAssertEqual(konst.first?.path.hasSuffix("Models/User.php"), true)
        let method = await a.definition(in: text, path: p, offset: off("u->save", delta: 5))
        XCTAssertEqual(method.first?.path.hasSuffix("Models/User.php"), true)
        let fn = await a.definition(in: "<?php\nformat_money(1);", path: "/tmp/x.php", offset: 8)
        XCTAssertTrue(fn.first?.path.hasSuffix("helpers.php") ?? false)
    }

    func testUpdateRemove() async {
        let a = makeIndex(rootA)
        await a.build(progress: nil)
        await a.update(path: "/virtual/New.php", text: "<?php\nclass BrandNew { function go() {} }")
        let r = await a.lookupClass("BrandNew")
        XCTAssertEqual(r.count, 1)
        let inFile = await a.symbols(inFile: "/virtual/New.php")
        XCTAssertEqual(inFile.count, 2)
        await a.remove(path: "/virtual/New.php")
        let gone = await a.lookupClass("BrandNew")
        XCTAssertTrue(gone.isEmpty)
    }

    /// Following changes one file at a time must leave the same index as building it again.
    func testChangesGiveTheSameAnswersAsANewIndex() async {
        let r = makeTempDir("incremental"), c = makeTempDir("incrementalcache"), c2 = makeTempDir("incrementalcache2")
        defer { for d in [r, c, c2] { try? FileManager.default.removeItem(at: d) } }
        for i in 0..<6 {
            write(r, "src/K\(i).php", "<?php\nnamespace App;\nclass K\(i) extends Base { public function run\(i)() {} }\nfunction help() {}\n")
        }
        write(r, "src/Base.php", "<?php\nnamespace App;\nclass Base { public function shared() {} }\n")
        let idx = SymbolIndex(root: r.path, cacheDirectory: c, excludedFolders: [])
        await idx.build(progress: nil)
        _ = await idx.search("K", limit: 5)

        let files = ["src/K1.php": "<?php\nnamespace App;\nclass Renamed extends Base { public function run1() {} }\nfunction help() {}\n",
                     "src/A.php": "<?php\nnamespace App;\nclass K4 {}\nfunction help() {}\n"]
        for (rel, text) in files { write(r, rel, text) }
        try? FileManager.default.removeItem(at: r.appendingPathComponent("src/K2.php"))
        await idx.refresh(paths: ["src/K1.php", "src/A.php", "src/K2.php", "src/K3.php"].map { r.path + "/" + $0 })

        let fresh = SymbolIndex(root: r.path, cacheDirectory: c2, excludedFolders: [])
        await fresh.build(progress: nil)
        for q in ["K", "run", "help", "Ren", "K2", "App\\K", "K4::", "Renamed::run"] {
            let a = await idx.search(q, limit: 50), b = await fresh.search(q, limit: 50)
            XCTAssertEqual(a.map { "\($0.qualifiedName) \($0.location.path)" }, b.map { "\($0.qualifiedName) \($0.location.path)" }, q)
        }
        for cls in ["App\\K4", "App\\K2", "App\\K1", "App\\Renamed"] {
            let a = await idx.lookupClass(cls), b = await fresh.lookupClass(cls)
            XCTAssertEqual(a.map(\.location.path), b.map(\.location.path), cls)
        }
        let a = await idx.lookupFunction("App\\help"), b = await fresh.lookupFunction("App\\help")
        XCTAssertEqual(a.map(\.location.path), b.map(\.location.path))
        XCTAssertEqual(a.count, 6)
        let member = await idx.lookupMember(classFQN: "App\\Renamed", member: "shared")
        XCTAssertEqual(member.count, 1)
    }

    func testAnUnchangedProjectDoesNotRewriteTheCache() async throws {
        let r = makeTempDir("nosave"), c = makeTempDir("nosavecache")
        defer { for d in [r, c] { try? FileManager.default.removeItem(at: d) } }
        write(r, "a.php", "<?php class A {}")
        await SymbolIndex(root: r.path, cacheDirectory: c, excludedFolders: []).build(progress: nil)
        let file = c.appendingPathComponent("symbols-cache.plist")
        let old = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        func written() throws -> Date { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) }
        await SymbolIndex(root: r.path, cacheDirectory: c, excludedFolders: []).build(progress: nil)
        XCTAssertEqual(try written().timeIntervalSince(old), 0, accuracy: 1)
        write(r, "b.php", "<?php class B {}")
        await SymbolIndex(root: r.path, cacheDirectory: c, excludedFolders: []).build(progress: nil)
        XCTAssertGreaterThan(try written().timeIntervalSince(old), 60)
    }

    func testIndexingSpeed() async {
        let r = makeTempDir("perf")
        defer { try? FileManager.default.removeItem(at: r) }
        for i in 0..<2000 {
            var s = "<?php\nnamespace P\\N\(i % 20);\nuse A\\B;\nclass K\(i) extends B {\n"
            for m in 0..<8 { s += "  public function m\(m)(int $a): int { $x = [1,2]; foreach ($x as $y) { if ($y) { return $a; } } return 0; }\n" }
            s += "}\n"
            write(r, "src/d\(i % 20)/K\(i).php", s)
        }
        let c = makeTempDir("perfcache")
        defer { try? FileManager.default.removeItem(at: c) }
        let idx = SymbolIndex(root: r.path, cacheDirectory: c, excludedFolders: [])
        let t0 = Date()
        await idx.build(progress: nil)
        let dt = Date().timeIntervalSince(t0)
        print("indexed 2000 files in \(dt)s")
        XCTAssertLessThan(dt, 10)
        let t1 = Date()
        let res = await idx.search("K19", limit: 10)
        print("search in \(Date().timeIntervalSince(t1))s")
        XCTAssertFalse(res.isEmpty)
    }
}
