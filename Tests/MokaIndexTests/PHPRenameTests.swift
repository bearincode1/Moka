import XCTest
@testable import MokaIndex

/// What changes in each file when a PHP class gets another name or another namespace.
final class PHPRenameTests: XCTestCase {
    /// `moves`: "Old>New" full names. `moved`: the namespace of this file, as it was and as it will be.
    private func check(_ before: String, _ after: String, _ moves: [String], moved: (String, String)? = nil, known: Set<String> = [], line: UInt = #line) {
        var map: [String: String] = [:]
        for m in moves { let p = m.components(separatedBy: ">"); map[p[0]] = p[1] }
        let edits = PHPRename.edits(in: before, classes: map, namespace: moved.map { (old: $0.0, new: $0.1) }) { known.contains($0) }
        XCTAssertEqual(PHPRename.apply(edits, to: before), after, line: line)
    }
    private let rename = [#"App\Cart>App\Basket"#], move = [#"App\Cart>Shop\Cart"#], both = [#"App\Cart>Shop\Basket"#]

    func testTheClassItself() {
        check("<?php\nnamespace App;\n/** A Cart. */\nfinal class Cart {\n  public static function make(): Cart { return new Cart(); }\n  function cart(Cart $Cart) { return $this->Cart ?? self::Cart; }\n}\n",
              "<?php\nnamespace App;\n/** A Cart. */\nfinal class Basket {\n  public static function make(): Basket { return new Basket(); }\n  function cart(Basket $Cart) { return $this->Cart ?? self::Cart; }\n}\n", rename)
    }

    func testEveryWayToNameIt() {
        let head = "<?php\nnamespace App;\n"
        for (a, b) in [("new Cart;", "new Basket;"), ("Cart::make();", "Basket::make();"), ("$x instanceof Cart;", "$x instanceof Basket;"),
                       ("class A extends Cart implements B {}", "class A extends Basket implements B {}"), ("function f(?Cart $a, Cart|null $b, Cart ...$c): ?Cart {}", "function f(?Basket $a, Basket|null $b, Basket ...$c): ?Basket {}"),
                       ("class A { private readonly Cart $c; const Cart X = 1; use Cart; }", "class A { private readonly Basket $c; const Basket X = 1; use Basket; }"),
                       ("try {} catch (B | Cart $e) {}", "try {} catch (B | Basket $e) {}"), ("#[Cart(1), X(Cart::class)] class A {}", "#[Basket(1), X(Basket::class)] class A {}"),
                       (#"\App\Cart::x();"#, #"\App\Basket::x();"#), (#"namespace\Cart::x();"#, #"namespace\Basket::x();"#), ("CART::x();", "Basket::x();"),
                       ("fn(Cart $c): Cart => $c;", "fn(Basket $c): Basket => $c;"), ("switch ($a) { case Cart::X: }", "switch ($a) { case Basket::X: }")] {
            check(head + a, head + b, rename)
        }
    }

    func testWhatOnlyLooksLikeIt() {
        for text in ["Cart();", "$a->Cart;", "$a?->Cart();", "A::Cart;", "function Cart() {}", "const Cart = 1;", "f(Cart: 1);", "enum E { case Cart; case B = 1; }", "// new Cart\n'Cart';",
                     #"\Cart::x(); Other\Cart::x();"#, "$Cart = 1;", "class A { use T { Cart as b; } }", "<<<X\nnew Cart\nX;"] {
            check("<?php\nnamespace App;\n" + text, "<?php\nnamespace App;\n" + text, rename)
        }
        check("<?php\nnamespace B;\nuse C\\Cart;\nnew Cart;", "<?php\nnamespace B;\nuse C\\Cart;\nnew Cart;", rename)
        check("new Cart <b>App\\Cart</b> <?php namespace App; new Cart ?> new Cart", "new Cart <b>App\\Cart</b> <?php namespace App; new Basket ?> new Cart", rename)
    }

    func testImports() {
        check("<?php\nnamespace B;\nuse App\\Cart;\nuse App\\Cart as C;\nnew Cart; new C;", "<?php\nnamespace B;\nuse App\\Basket;\nuse App\\Basket as C;\nnew Basket; new C;", rename)
        check("<?php\nuse App\\Cart;\nuse Other\\Basket;\nnew Cart; new Basket;", "<?php\nuse App\\Basket as Cart;\nuse Other\\Basket;\nnew Cart; new Basket;", rename)
        check("<?php\nnamespace B;\nuse App\\Cart;\nnew Cart; new Basket;", "<?php\nnamespace B;\nuse App\\Basket as Cart;\nnew Cart; new Basket;", rename)
        check("<?php\nnamespace B;\nuse App;\nnew App\\Cart; f(function () use ($a) { new App\\Cart; });", "<?php\nnamespace B;\nuse App;\nnew App\\Basket; f(function () use ($a) { new App\\Basket; });", rename)
        check("<?php\nnamespace B;\nuse App;\nnew App\\Cart;", "<?php\nnamespace B;\nuse App;\nnew \\Shop\\Cart;", move)
        check("<?php\nnamespace B;\nuse App\\Cart;\nnew Cart; new Cart\\Line; /** @var Cart\\Line $l */", "<?php\nnamespace B;\nuse App\\Basket;\nnew Basket; new \\App\\Cart\\Line; /** @var \\App\\Cart\\Line $l */", rename)
        check("<?php\nuse App\\{Cart, Line as L};\nnew Cart; new L;", "<?php\nuse App\\{Basket, Line as L};\nnew Basket; new L;", rename)
        check("<?php\nuse App\\{Cart, Line};\nnew Cart;", "<?php\nuse App\\{Line};\nuse Shop\\Cart;\nnew Cart;", move)
        check("<?php\nuse App\\{\n    Line,\n    Cart\n};\nnew Cart;", "<?php\nuse App\\{\n    Line,\n    \n};\nuse Shop\\Basket;\nnew Basket;", both)
        check("<?php\nuse App\\{Cart, Line};\nnew Cart;", "<?php\nuse Shop\\{Cart, Line};\nnew Cart;", move + [#"App\Line>Shop\Line"#])
    }

    func testANeighbourNeedsAnImportOnceItLeaves() {
        check("<?php\nnamespace App;\nuse B\\C;\nuse Z\\Y;\n\nnew Cart; new Cart;", "<?php\nnamespace App;\nuse B\\C;\nuse Z\\Y;\nuse Shop\\Cart;\n\nnew Cart; new Cart;", move)
        check("<?php\nnamespace App;\n\nnew Cart;", "<?php\nnamespace App;\n\nuse Shop\\Basket;\n\nnew Basket;", both)
        check("<?php\nnamespace App;\nuse Z\\Basket;\nnew Cart;", "<?php\nnamespace App;\nuse Z\\Basket;\nnew \\Shop\\Basket;", both)
        check("<?php\ndeclare(strict_types=1);\nnew Cart;", "<?php\ndeclare(strict_types=1);\n\nuse Shop\\Cart;\nnew Cart;", ["Cart>Shop\\Cart"])
    }

    func testTheFileThatMoves() {
        check("<?php\nnamespace App;\nuse B\\C;\nclass Cart extends Base { function f(Line $l, C $c, Unknown $u): Cart { strlen(''); } }",
              "<?php\nnamespace Shop;\nuse B\\C;\nuse App\\Base;\nuse App\\Line;\nclass Cart extends Base { function f(Line $l, C $c, Unknown $u): Cart { strlen(''); } }",
              move, moved: ("App", "Shop"), known: [#"App\Base"#, #"App\Line"#])
        check("<?php\nnamespace App;\nclass Cart { function f(Line $l) {} }", "<?php\nnamespace Shop;\nclass Cart { function f(Line $l) {} }",
              move + [#"App\Line>Shop\Line"#], moved: ("App", "Shop"), known: [#"App\Line"#])
        check("<?php\nnamespace App {\nclass Cart { function f(Line $l) {} }\n}", "<?php\nnamespace Shop {\n\nuse App\\Line;\nclass Cart { function f(Line $l) {} }\n}",
              move, moved: ("App", "Shop"), known: [#"App\Line"#])
    }

    func testDocComments() {
        let head = "<?php\nnamespace App;\n"
        check(head + "/**\n * The Cart is a Cart.\n * @param Cart|null $a the Cart\n * @return array<int, Cart[]> all\n * @throws \\App\\Cart\n * @see Cart::total() {@see Cart} Cart\n * @method Cart add(Cart $c, int $n)\n */",
              head + "/**\n * The Cart is a Cart.\n * @param Basket|null $a the Cart\n * @return array<int, Basket[]> all\n * @throws \\App\\Basket\n * @see Basket::total() {@see Basket} Cart\n * @method Basket add(Basket $c, int $n)\n */", rename)
        check(head + "/** @var Cart $c */", head + "/** @var \\Shop\\Cart $c */", move)
        check(head + "/** @var Cart $c */\n$c = new Cart;", "<?php\nnamespace App;\n\nuse Shop\\Cart;\n/** @var Cart $c */\n$c = new Cart;", move)
        check(head + "/** @var array{Cart: Cart} $c */", head + "/** @var array{Cart: Basket} $c */", rename)
    }

    func testNamesInTexts() {
        check(#"<?php f('App\Cart', "App\\Cart", '\App\Cart::total', 'App\Cart@run', 'App\Carts', 'Cart', 'see App\Cart');"#,
              #"<?php f('App\Basket', "App\\Basket", '\App\Basket::total', 'App\Basket@run', 'App\Carts', 'Cart', 'see App\Cart');"#, rename)
        let yaml = "services:\n  App\\Cart: ~\n  x: { class: 'App\\Cart', y: \"App\\\\Cart\", z: App\\Cart\\Line, w: MyApp\\Cart, v: \\App\\Cart::go }\n"
        XCTAssertEqual(PHPRename.apply(PHPRename.edits(inText: yaml, classes: [#"App\Cart"#: #"Shop\Cart"#]), to: yaml),
                       "services:\n  Shop\\Cart: ~\n  x: { class: 'Shop\\Cart', y: \"Shop\\\\Cart\", z: App\\Cart\\Line, w: MyApp\\Cart, v: \\Shop\\Cart::go }\n")
    }

    /// A constant is written like the class but for its capitals.
    func testAConstantOfTheSameName() {
        for text in ["f(CART);", "match (1) { CART => 2 };", "$a ? CART : 1;", "if ($a & CART) {}", "[1, CART];"] {
            check("<?php\nnamespace App;\n" + text, "<?php\nnamespace App;\n" + text, rename)
        }
    }

    func testAGroupThatLosesItsMembers() {
        check("<?php\nuse App\\{Cart as C, Line};\nnew C;", "<?php\nuse App\\{Line};\nuse Shop\\Cart as C;\nnew C;", move)
        check("<?php\nuse App\\{Cart, Line};\nnew Cart; new Line;", "<?php\nuse Shop\\{Cart};\nuse Web\\Line;\nnew Cart; new Line;", move + [#"App\Line>Web\Line"#])
        check("<?php\nuse App\\{Cart, function total};\nnew Cart; total();", "<?php\nuse App\\{function total};\nuse Shop\\Cart;\nnew Cart; total();", move)
        check("<?php\nuse App\\{Cart, function total};\nnew Cart;", "<?php\nuse App\\{Basket, function total};\nnew Basket;", rename)
        check("<?php\nuse function App\\{Cart};\nCart();", "<?php\nuse function App\\{Cart};\nCart();", move)
    }

    func testWindowsLinesAndLettersOutsideASCII() {
        check("<?php\r\nnamespace App;\r\n// ñandú €\r\nclass Año extends Cart {}\r\n", "<?php\r\nnamespace App;\r\n// ñandú €\r\nclass Año extends Basket {}\r\n", rename)
        check("<?php\nnamespace App;\nnew Año;", "<?php\nnamespace App;\nnew Día;", [#"App\Año>App\Día"#])
    }

    /// An import that is no longer needed, as the class comes to live here, still says where it is.
    func testAnImportOfAClassThatComesHere() {
        check("<?php\nnamespace Shop;\nuse App\\Cart;\nnew Cart;", "<?php\nnamespace Shop;\nuse Shop\\Cart;\nnew Cart;", move)
        check("<?php\nnamespace Shop;\nnew \\App\\Cart; function f(\\App\\Cart $c) {}", "<?php\nnamespace Shop;\nnew \\Shop\\Cart; function f(\\Shop\\Cart $c) {}", move)
    }

    func testNothingToChangeIsNothing() {
        for text in ["", "<?php", "<?php namespace", "<?php use", "<?php use App\\{", "<?php namespace App; class", "<?php /** @param", "<?php '", "<?php #[", "<?php namespace App; use A as"] {
            check(text, text, rename)
        }
    }
}
