import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:snatch_dash/data/app_database.dart';
import 'package:snatch_dash/data/installed_packs_repository.dart';
import 'package:snatch_dash/data/sqlite_garage_repository.dart';
import 'package:snatch_dash/models/offline_map.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory directory;
  late String path;
  late AppDatabase app;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('snatch-db-migration-');
    path = '${directory.path}/opendash.db';
    app = AppDatabase.forTesting(path);
  });
  tearDown(() async {
    await app.close();
    await directory.delete(recursive: true);
  });

  Future<void> createV1() async {
    final db = await databaseFactory.openDatabase(path);
    try {
      final sql = await File('test/data/fixtures/schema_v1.sql').readAsString();
      for (final statement in sql.split(';')) {
        if (statement.trim().isNotEmpty) await db.execute(statement);
      }
    } finally {
      await db.close();
    }
  }

  test(
    'real v1 migration preserves every user table and matches fresh v2 schema',
    () async {
      await createV1();
      final old = await databaseFactory.openDatabase(path);
      final before = await rows(old);
      await old.close();

      final db = await app.database;
      expect(await db.getVersion(), 2);
      for (final table in userTables) {
        expect(await db.query(table), before[table], reason: table);
      }
      final fresh = AppDatabase.forTesting('${directory.path}/fresh.db');
      try {
        expect(await schema(db), await schema(await fresh.database));
      } finally {
        await fresh.close();
      }
      final garage = SqliteGarageRepository(db: app);
      expect((await garage.expenses('bike')).single.note, 'Chain');
      expect((await garage.fuelFills('bike')).single.odometerKm, 2500);
      await garage.addExpense('Fuel', 500, 'After migration', 2000, 'bike');
      final packs = SqliteInstalledPacksRepository(db: app);
      await packs.put(
        const InstalledPack(
          code: 'ru-len',
          sha256: 'sentinel',
          generatedAt: 'T1',
          sizeBytes: 123,
          installedAtMs: 2000,
        ),
      );
      await app.close();
      expect((await garage.expenses('bike')).map((e) => e.note), [
        'After migration',
        'Chain',
      ]);
      expect((await packs.list()).single.sha256, 'sentinel');
      expect(
        (await (await app.database).query('ride')).single['track_polyline'],
        'encoded-track',
      );
    },
  );

  test(
    'newer schema is rejected without changing its version, structure or rows',
    () async {
      await createV1();
      var db = await app.database;
      await db.execute(
        'CREATE TABLE future_payload (id INTEGER PRIMARY KEY, value TEXT NOT NULL)',
      );
      await db.insert('future_payload', {'id': 1, 'value': 'must survive'});
      await db.setVersion(3);
      final beforeSchema = await schema(db);
      final beforeRows = await rows(db, includeFuture: true);
      await app.close();

      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          app.database,
          throwsA(
            isA<DatabaseVersionTooNew>()
                .having((e) => e.actual, 'actual schema', 3)
                .having((e) => e.supported, 'supported schema', 2),
          ),
        );
        db = await databaseFactory.openDatabase(path);
        try {
          expect(await db.getVersion(), 3);
          expect(await schema(db), beforeSchema);
          expect(await rows(db, includeFuture: true), beforeRows);
        } finally {
          await db.close();
        }
      }
    },
  );

  test(
    'legacy unguarded downgrade falsifies version and cannot be treated as supported round-trip',
    () async {
      await createV1();
      await app.database;
      await app.close();
      final legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(version: 1),
      );
      expect(await legacy.getVersion(), 1);
      expect(await legacy.query('installed_pack'), isEmpty);
      await legacy.close();
      await expectLater(app.database, throwsA(isA<DatabaseException>()));
      final db = await databaseFactory.openDatabase(path);
      try {
        expect(await db.getVersion(), 1);
        expect((await db.query('expense')).single['note'], 'Chain');
        expect((await db.query('ride')).single['distance_meters'], 12345.5);
      } finally {
        await db.close();
      }
    },
  );
}

const userTables = [
  'expense',
  'fuel_fillup',
  'maintenance_item',
  'vehicle_state',
  'saved_location',
  'ride',
];

Future<Map<String, Object?>> schema(Database db) async {
  final tables = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  );
  return {
    for (final row in tables)
      row['name']! as String: {
        'columns': await db.rawQuery('PRAGMA table_info("${row['name']}")'),
        'foreignKeys': await db.rawQuery(
          'PRAGMA foreign_key_list("${row['name']}")',
        ),
        'indexes': await db.rawQuery('PRAGMA index_list("${row['name']}")'),
      },
  };
}

Future<Map<String, List<Map<String, Object?>>>> rows(
  Database db, {
  bool includeFuture = false,
}) async => {
  for (final table in userTables) table: await db.query(table),
  if (includeFuture) 'future_payload': await db.query('future_payload'),
};
