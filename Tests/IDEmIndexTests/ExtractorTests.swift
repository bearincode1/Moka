import XCTest
@testable import IDEmIndex
import IDEmCore

final class ExtractorTests: XCTestCase {
    let sample = #"""
    <?php
    declare(strict_types=1);

    namespace App\Models;

    use Illuminate\Database\Eloquent\{Model, Builder as QB};
    use Some\Thing as Other;
    use function Foo\bar;
    use App\Contracts\Fooable;

    #[Attribute(Attribute::TARGET_CLASS)]
    final class User extends Model implements Fooable, \Countable
    {
        use HasFactory, Notifiable { Notifiable::x insteadof HasFactory; }

        public const ROLE = 'admin', OTHER = 2;
        private const string TYPED = 'x';
        public static int $count = 0;
        protected $fillable = ['a', 'b'];

        public function __construct(
            private readonly string $name,
            public int $age = 3,
            $plain = null,
        ) {}

        public static function make(): static { $x = "class Fake {"; return new static; }
        abstract protected function hidden(): void;
        private function secret() { $f = function () use ($x) { class_exists('x'); }; }
    }

    $text = <<<EOT
    class NotAClass {
        function nope() {}
    }
    EOT;
    $s = 'class AlsoNot {}';
    // class Commented {}
    /* interface Blocked {} */

    interface HasName extends A, B { const X = 1; public function name(): string; }
    trait Loggable { public $log; function log() {} }
    enum Suit: string implements HasName {
        case Hearts = 'H';
        case Spades = 'S';
        const Wild = self::Spades;
        public function name(): string { return $this->value; }
    }
    function helper(int $a): int { return $a; }
    const GLOBAL_C = 5;
    define('LEGACY', 1);
    $anon = new class extends User { public function inner() {} };
    echo User::class;
    """#

    func testExtraction() {
        let f = PHPSymbolExtractor.extract(source: sample, path: "/x/User.php")
        XCTAssertEqual(f.namespace, "App\\Models")
        XCTAssertEqual(f.uses["Model"], "Illuminate\\Database\\Eloquent\\Model")
        XCTAssertEqual(f.uses["QB"], "Illuminate\\Database\\Eloquent\\Builder")
        XCTAssertEqual(f.uses["Other"], "Some\\Thing")
        XCTAssertEqual(f.functionUses["bar"], "Foo\\bar")
        XCTAssertEqual(f.uses["Fooable"], "App\\Contracts\\Fooable")
        let names = Set(f.symbols.map { $0.qualifiedName })
        for n in ["App\\Models\\User", "App\\Models\\User::ROLE", "App\\Models\\User::OTHER", "App\\Models\\User::TYPED",
                  "App\\Models\\User::$count", "App\\Models\\User::$fillable", "App\\Models\\User::$name", "App\\Models\\User::$age",
                  "App\\Models\\User::__construct", "App\\Models\\User::make", "App\\Models\\User::hidden", "App\\Models\\User::secret",
                  "App\\Models\\HasName", "App\\Models\\Loggable", "App\\Models\\Suit", "App\\Models\\Suit::Hearts",
                  "App\\Models\\Suit::Spades", "App\\Models\\Suit::Wild", "App\\Models\\helper", "App\\Models\\GLOBAL_C", "LEGACY"] {
            XCTAssertTrue(names.contains(n), "missing \(n)")
        }
        for bad in ["NotAClass", "Fake", "AlsoNot", "Commented", "Blocked", "nope", "inner", "plain", "x"] {
            XCTAssertFalse(f.symbols.contains { $0.name == bad }, "unexpected \(bad)")
        }
        let user = f.symbols.first { $0.name == "User" }!
        XCTAssertEqual(user.kind, .class)
        XCTAssertEqual(user.parent, "Illuminate\\Database\\Eloquent\\Model")
        XCTAssertEqual(user.interfaces, ["App\\Contracts\\Fooable", "Countable"])
        XCTAssertEqual(user.traits, ["App\\Models\\HasFactory", "App\\Models\\Notifiable"])
        XCTAssertEqual(f.symbols.first { $0.name == "Suit" }?.kind, .enum)
        XCTAssertEqual(f.symbols.first { $0.name == "Loggable" }?.kind, .trait)
        XCTAssertEqual(f.symbols.first { $0.name == "HasName" }?.interfaces, ["App\\Models\\A", "App\\Models\\B"])
        let make = f.symbols.first { $0.name == "make" }!
        XCTAssertTrue(make.isStatic); XCTAssertEqual(make.visibility, "public")
        XCTAssertEqual(f.symbols.first { $0.name == "secret" }?.visibility, "private")
        XCTAssertEqual(f.symbols.first { $0.name == "name" && $0.kind == .property }?.visibility, "private")
        XCTAssertEqual(f.symbols.first { $0.name == "age" }?.visibility, "public")
        // positions
        XCTAssertEqual(user.line, 11)
        XCTAssertEqual(user.column, 12)
    }

    func testResolveClassName() {
        let f = PHPSymbolExtractor.extract(source: sample, path: "x")
        XCTAssertEqual(f.resolveClassName("\\Foo\\Bar"), "Foo\\Bar")
        XCTAssertEqual(f.resolveClassName("Model"), "Illuminate\\Database\\Eloquent\\Model")
        XCTAssertEqual(f.resolveClassName("Other\\Deep"), "Some\\Thing\\Deep")
        XCTAssertEqual(f.resolveClassName("Local"), "App\\Models\\Local")
        XCTAssertEqual(f.resolveClassName("self"), "self")
    }

    func testPerformanceSmoke() {
        var big = "<?php\nnamespace A\\B;\nuse X\\Y;\n"
        for c in 0..<20 {
            big += "class C\(c) extends Y {\n"
            for m in 0..<10 { big += "  public function m\(m)(int $a): int { $x = [1,2,3]; foreach ($x as $y) { if ($y) { return $a; } } return 0; }\n" }
            big += "}\n"
        }
        measure { for _ in 0..<100 { _ = PHPSymbolExtractor.extract(source: big, path: "p") } }
    }
}
