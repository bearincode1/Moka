import XCTest
@testable import MokaIndex
import MokaCore

final class FrameworkTests: XCTestCase {
    var laravel: URL!, symfony: URL!

    override func setUp() {
        laravel = makeTempDir("laravel"); symfony = makeTempDir("symfony")
        write(laravel, "composer.json", #"{"require":{"laravel/framework":"^11"}}"#)
        write(laravel, "routes/web.php", """
        <?php
        use Illuminate\\Support\\Facades\\Route;

        Route::get('/', fn () => view('welcome'))->name('home');
        Route::name('admin.')->prefix('admin')->group(function () {
            Route::get('/users', [UserController::class, 'index'])->name('users.index');
        });
        Route::resource('photos', PhotoController::class);
        """)
        write(laravel, "config/app.php", """
        <?php
        return [
            'name' => env('APP_NAME', 'Laravel'),
            'providers' => [
                'a' => 1,
            ],
            'nested' => ['deep' => ['key' => 'v']],
        ];
        """)
        write(laravel, "resources/views/welcome.blade.php", "hi")
        write(laravel, "resources/views/admin/users/index.blade.php", "hi")
        write(laravel, "resources/views/components/forms/input.blade.php", "x")
        write(laravel, "app/View/Components/Forms/Input.php", "<?php\nnamespace App\\View\\Components\\Forms;\nclass Input {}\n")
        write(laravel, ".env", "# c\nAPP_NAME=Foo\nDB_HOST=localhost\n")
        write(laravel, "lang/en/messages.php", "<?php\nreturn [\n 'welcome' => 'Hi',\n 'nested' => ['x' => 'y'],\n];\n")
        write(laravel, "lang/en.json", "{\n \"Hello there\": \"Hola\"\n}\n")
        write(laravel, "public/css/app.css", "")

        write(symfony, "composer.json", #"{"require":{"symfony/framework-bundle":"^7"}}"#)
        write(symfony, "templates/base.html.twig", "<html>")
        write(symfony, "templates/blog/index.html.twig", "x")
        write(symfony, "src/Controller/BlogController.php", """
        <?php
        namespace App\\Controller;

        #[Route('/blog', name: 'blog_')]
        class BlogController extends AbstractController
        {
            #[Route('/', name: 'index')]
            public function index() { return $this->render('blog/index.html.twig'); }

            /** @Route("/old", name="old_route") */
            public function old() { return $this->redirectToRoute('blog_index'); }
        }
        """)
        write(symfony, "config/routes.yaml", "home:\n    path: /\n    controller: App\\Controller\\X::y\n")
        write(symfony, "config/services.yaml", """
        parameters:
            app.admin_email: 'a@b.c'

        services:
            _defaults:
                autowire: true
            App\\Service\\Mailer:
                arguments: ['%app.admin_email%']
            app.mailer: '@App\\Service\\Mailer'
            App\\Other:
                arguments: ['@app.mailer']
        """)
    }
    override func tearDown() {
        for u in [laravel, symfony] { try? FileManager.default.removeItem(at: u!) }
    }

    func at(_ text: String, _ needle: String, _ delta: Int) -> Int { (text as NSString).range(of: needle).location + delta }

    func testDetect() {
        XCTAssertEqual(FrameworkNavigator(root: laravel.path).framework, .laravel)
        XCTAssertEqual(FrameworkNavigator(root: symfony.path).framework, .symfony)
        XCTAssertEqual(FrameworkNavigator(root: makeTempDir("none").path).framework, .none)
    }

    func testLaravelDefinitions() {
        let nav = FrameworkNavigator(root: laravel.path)
        var t = "<?php\n$x = route('admin.users.index');\n"
        var d = nav.definitions(in: t, path: "/a.php", language: .php, offset: at(t, "admin.users", 3))
        XCTAssertEqual(d.count, 1)
        XCTAssertTrue(d[0].path.hasSuffix("routes/web.php"))
        XCTAssertEqual(d[0].range.start.line, 5)

        t = "route('home')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 8)
        XCTAssertEqual(d.first?.range.start.line, 3)

        t = "return redirect()->route('photos.show');"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: at(t, "photos", 2))
        XCTAssertEqual(d.count, 1)

        t = "config('app.nested.deep.key')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 10)
        XCTAssertTrue(d.first?.path.hasSuffix("config/app.php") ?? false)
        XCTAssertEqual(d.first?.range.start.line, 6)

        t = "view('admin.users.index')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 10)
        XCTAssertTrue(d.first?.path.hasSuffix("resources/views/admin/users/index.blade.php") ?? false)

        t = "@extends('welcome')"
        d = nav.definitions(in: t, path: "/a.blade.php", language: .blade, offset: 13)
        XCTAssertTrue(d.first?.path.hasSuffix("welcome.blade.php") ?? false)

        t = "<x-forms.input name=\"a\" />"
        d = nav.definitions(in: t, path: "/a.blade.php", language: .blade, offset: 6)
        XCTAssertEqual(d.count, 2)

        t = "env('DB_HOST')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 8)
        XCTAssertEqual(d.first?.range.start.line, 2)

        t = "__('messages.nested.x')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 8)
        XCTAssertTrue(d.first?.path.hasSuffix("lang/en/messages.php") ?? false)
        t = "__('Hello there')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 8)
        XCTAssertTrue(d.first?.path.hasSuffix("lang/en.json") ?? false)

        t = "asset('css/app.css')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 10)
        XCTAssertTrue(d.first?.path.hasSuffix("public/css/app.css") ?? false)

        t = "other('home')"
        XCTAssertTrue(nav.definitions(in: t, path: "/a.php", language: .php, offset: 8).isEmpty)
    }

    func testLaravelCompletions() {
        let nav = FrameworkNavigator(root: laravel.path)
        var t = "route('ad"
        var items = nav.completions(in: t, path: "/a.php", language: .php, offset: t.utf16.count)
        XCTAssertEqual(items.map { $0.label }, ["admin.users.index"])
        XCTAssertEqual(items.first?.detail, "routes/web.php")
        XCTAssertEqual(items.first?.kind, .constant)
        t = "view('"
        items = nav.completions(in: t, path: "/a.php", language: .php, offset: t.utf16.count)
        XCTAssertTrue(items.contains { $0.label == "welcome" && $0.kind == .file })
        t = "config('app."
        items = nav.completions(in: t, path: "/a.php", language: .php, offset: t.utf16.count)
        XCTAssertTrue(items.contains { $0.label == "app.name" })
        t = "env('"
        items = nav.completions(in: t, path: "/a.php", language: .php, offset: t.utf16.count)
        XCTAssertEqual(Set(items.map { $0.label }), ["APP_NAME", "DB_HOST"])
        t = "$x = 'plain"
        XCTAssertTrue(nav.completions(in: t, path: "/a.php", language: .php, offset: t.utf16.count).isEmpty)
    }

    func testSymfony() {
        let nav = FrameworkNavigator(root: symfony.path)
        var t = "{% extends 'base.html.twig' %}"
        var d = nav.definitions(in: t, path: "/t.html.twig", language: .twig, offset: 16)
        XCTAssertTrue(d.first?.path.hasSuffix("templates/base.html.twig") ?? false)
        t = "{{ include('blog/index.html.twig') }}"
        d = nav.definitions(in: t, path: "/t.html.twig", language: .twig, offset: 16)
        XCTAssertEqual(d.count, 1)
        t = "<a href=\"{{ path('blog_index') }}\">"
        d = nav.definitions(in: t, path: "/t.html.twig", language: .twig, offset: at(t, "blog_index", 2))
        XCTAssertTrue(d.first?.path.hasSuffix("BlogController.php") ?? false)
        XCTAssertEqual(d.first?.range.start.line, 6)
        t = "$this->generateUrl('blog_old_route')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 22)
        XCTAssertEqual(d.first?.range.start.line, 9)
        t = "return $this->render('blog/index.html.twig');"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 25)
        XCTAssertEqual(d.count, 1)
        t = "path('home')"
        d = nav.definitions(in: t, path: "/a.twig", language: .twig, offset: 8)
        XCTAssertTrue(d.first?.path.hasSuffix("routes.yaml") ?? false)
        t = "$this->getParameter('app.admin_email')"
        d = nav.definitions(in: t, path: "/a.php", language: .php, offset: 25)
        XCTAssertEqual(d.first?.range.start.line, 1)

        // yaml references
        let y = "        arguments: ['@app.mailer']"
        d = nav.definitions(in: y, path: "/config/services.yaml", language: .yaml, offset: at(y, "app.mailer", 3))
        XCTAssertEqual(d.first?.range.start.line, 8)
        let y2 = "arguments: ['%app.admin_email%']"
        d = nav.definitions(in: y2, path: "/config/services.yaml", language: .yaml, offset: 15)
        XCTAssertEqual(d.first?.range.start.line, 1)

        t = "{% include 'bl"
        let items = nav.completions(in: t, path: "/a.twig", language: .twig, offset: t.utf16.count)
        XCTAssertEqual(items.map { $0.label }, ["blog/index.html.twig"])
        t = "path('"
        XCTAssertEqual(Set(nav.completions(in: t, path: "/a.twig", language: .twig, offset: 6).map { $0.label }),
                       ["blog_index", "blog_old_route", "home"])
    }

    /// A change forgets only what its folder feeds.
    func testAChangeForgetsOnlyWhatItTouches() throws {
        let laravel = self.laravel.path
        let nav = FrameworkNavigator(root: laravel)
        func routes() -> [String] { nav.completions(in: "<?php route('", path: laravel + "/app/X.php", language: .php, offset: 13).map(\.label).sorted() }
        let before = routes()
        XCTAssertFalse(before.isEmpty)
        let file = laravel + "/routes/later.php"
        try "<?php Route::get('/later', fn () => 1)->name('added.later');".write(toFile: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: file) }
        nav.refresh(changed: [laravel + "/app/Http/Controllers/HomeController.php", laravel + "/config/app.php"])
        XCTAssertEqual(routes(), before, "a controller or a config file says nothing about the route files")
        nav.refresh(changed: [file])
        XCTAssertTrue(routes().contains("added.later"))
    }

    func testRefresh() {
        let nav = FrameworkNavigator(root: laravel.path)
        var t = "route('new.one')"
        XCTAssertTrue(nav.definitions(in: t, path: "/a.php", language: .php, offset: 9).isEmpty)
        write(laravel, "routes/api.php", "<?php\nRoute::get('/n')->name('new.one');\n")
        nav.refresh()
        t = "route('new.one')"
        XCTAssertEqual(nav.definitions(in: t, path: "/a.php", language: .php, offset: 9).count, 1)
    }
}
