import XCTest
@testable import MokaIndex
import MokaCore

final class ModelTests: XCTestCase {
    var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("idem-model-\(UUID().uuidString)")
        func w(_ rel: String, _ s: String) {
            let u = root.appendingPathComponent(rel)
            try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! s.write(to: u, atomically: true, encoding: .utf8)
        }
        w("composer.json", #"{"require":{"laravel/framework":"^11"}}"#)
        w("vendor/laravel/framework/src/Illuminate/Database/Eloquent/Model.php",
          "<?php\nnamespace Illuminate\\Database\\Eloquent;\nabstract class Model {}\n")
        w("database/migrations/2024_01_01_000000_create_users_table.php", """
        <?php
        use Illuminate\\Database\\Migrations\\Migration;
        use Illuminate\\Database\\Schema\\Blueprint;
        use Illuminate\\Support\\Facades\\Schema;
        return new class extends Migration {
            public function up(): void {
                Schema::create('users', function (Blueprint $table) {
                    $table->id();
                    $table->string('email')->unique();
                    $table->foreignId('team_id');
                    $table->timestamps();
                });
            }
        };
        """)
        w("app/Models/User.php", """
        <?php
        namespace App\\Models;
        use Illuminate\\Database\\Eloquent\\Model;
        /**
         * @property string $nickname
         */
        class User extends Model {
            protected $fillable = ['name', 'email'];
            protected $casts = ['is_admin' => 'bool'];
            public function posts() { return $this->hasMany(Post::class); }
            public function scopeActive($q) { return $q->where('active', 1); }
            public function getFullNameAttribute() { return 'x'; }
        }
        """)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func index() async -> SymbolIndex {
        let cache = root.appendingPathComponent(".cache")
        let idx = SymbolIndex(root: root.path, cacheDirectory: cache, excludedFolders: [".cache"])
        await idx.build(progress: nil)
        return idx
    }

    func testInstanceAttributeCompletion() async {
        let idx = await index()
        let nav = FrameworkNavigator(root: root.path)
        let text = "<?php\nuse App\\Models\\User;\n$user = User::find(1);\n$user->"
        let items = await nav.modelCompletions(in: text, path: root.path + "/app/x.php", offset: (text as NSString).length, index: idx)
        let labels = Set(items.map(\.label))
        for expected in ["email", "team_id", "created_at", "updated_at", "id", "name", "is_admin", "nickname", "posts", "full_name"] {
            XCTAssertTrue(labels.contains(expected), "missing \(expected) in \(labels.sorted())")
        }
    }

    func testStaticScopeAndBuilderCompletion() async {
        let idx = await index()
        let nav = FrameworkNavigator(root: root.path)
        let text = "<?php\nuse App\\Models\\User;\nUser::"
        let labels = Set(await nav.modelCompletions(in: text, path: root.path + "/app/x.php", offset: (text as NSString).length, index: idx).map(\.label))
        XCTAssertTrue(labels.contains("active"), "\(labels.sorted())")
        XCTAssertTrue(labels.contains("where"))
    }

    func testDefinitionGoesToMigrationColumn() async {
        let idx = await index()
        let nav = FrameworkNavigator(root: root.path)
        let text = "<?php\nuse App\\Models\\User;\n$user = new User;\necho $user->email;"
        let off = (text as NSString).range(of: "email").location + 2
        let locs = await nav.modelDefinitions(in: text, path: root.path + "/app/x.php", offset: off, index: idx)
        XCTAssertTrue(locs.first?.path.hasSuffix("create_users_table.php") ?? false, "\(locs)")
    }
}
