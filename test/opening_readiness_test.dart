import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/advanced_features.dart';
import 'package:restaurant_pos/main.dart';
import 'package:restaurant_pos/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Record id generation', () {
    test('ids are strictly increasing even inside one clock tick', () {
      final pos = Pos(repository: MemoryStoreRepository());
      final ids = List<int>.generate(500, (_) => pos.nextRecordId());
      for (var index = 1; index < ids.length; index++) {
        expect(ids[index], greaterThan(ids[index - 1]));
      }
      expect(ids.toSet().length, ids.length);
    });

    test('ids continue above records loaded from storage', () async {
      final repository = MemoryStoreRepository();
      final first = Pos(repository: repository);
      expect(first.stockChange(first.products.first, 5), isTrue);
      await first.flush();
      final loadedId = first.stockMovements.single.id;

      final restored = Pos(repository: repository);
      await restored.load();
      expect(restored.nextRecordId(), greaterThan(loadedId));
    });

    test('multi-product checkout persists every stock movement in SQLite', () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp('pos-unique-ids-');
      final repository = SqliteStoreRepository(
        databasePath: '${directory.path}/restaurant-pos.sqlite3',
        backupDirectoryPath: '${directory.path}/backups',
      );
      try {
        final pos = Pos(repository: repository);
        final table = pos.tables.first;
        for (final product in pos.products.take(6)) {
          expect(pos.add(table, product), isTrue);
        }
        expect(pos.sendKitchen(table), isTrue);
        final total = table.total;
        expect(pos.checkout(table, [PaymentPart('Kart', total)]), isTrue);
        await pos.flush();
        expect(pos.persistenceFailed, isFalse, reason: pos.persistenceError);

        final reloaded = Pos(repository: repository);
        await reloaded.load();
        final saleMovements =
            reloaded.stockMovements.where((m) => m.type == 'Satış').toList();
        expect(saleMovements.length, 6);
        expect(saleMovements.map((m) => m.id).toSet().length, 6);
        expect(reloaded.sales.single.total, total);
      } finally {
        await repository.close();
        await directory.delete(recursive: true);
      }
    });
  });

  group('Audit retention', () {
    test('ordinary rows are capped but critical rows are never trimmed', () {
      final pos = Pos(repository: MemoryStoreRepository());
      pos.log('Ödeme', 'Masa 1: 10,00 ₼');
      pos.log('Satış iadesi', 'Satış #1: 2,00 ₼');
      pos.log('Güvenlik', 'Başarısız PIN denemesi (1/5) · staff:Admin');
      pos.log('Kasa açıldı', 'Açılış nakdi: 50,00 ₼');
      pos.log('İndirim', 'Masa 2: %10 · Personel');
      pos.log('Personel', 'Personel eklendi: Ali (Kasiyer)');
      for (var index = 0; index < Pos.ordinaryAuditLimit + 500; index++) {
        pos.log('Sipariş', 'Masa 3: ürün $index');
      }
      final ordinary = pos.audit.where((e) => !Pos.isCriticalAudit(e)).toList();
      expect(ordinary.length, Pos.ordinaryAuditLimit);
      // Newest ordinary rows are kept, oldest are dropped.
      expect(ordinary.first.detail, 'Masa 3: ürün ${Pos.ordinaryAuditLimit + 499}');
      expect(ordinary.any((e) => e.detail == 'Masa 3: ürün 0'), isFalse);
      for (final action in ['Ödeme', 'Satış iadesi', 'Güvenlik', 'Kasa açıldı', 'İndirim', 'Personel']) {
        expect(pos.audit.where((e) => e.action == action).length, 1, reason: action);
      }
    });

    test('critical audit rows survive SQLite reload and backup restore', () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp('pos-audit-retention-');
      final repository = SqliteStoreRepository(
        databasePath: '${directory.path}/restaurant-pos.sqlite3',
        backupDirectoryPath: '${directory.path}/backups',
      );
      try {
        final pos = Pos(repository: repository);
        pos.log('Satış iadesi', 'kritik-iade');
        pos.log('Güvenlik', 'kritik-pin');
        for (var index = 0; index < Pos.ordinaryAuditLimit + 50; index++) {
          pos.log('Mutfak', 'sıradan $index');
        }
        pos.save();
        await pos.flush();

        final reloaded = Pos(repository: repository);
        await reloaded.load();
        expect(reloaded.audit.any((e) => e.detail == 'kritik-iade'), isTrue);
        expect(reloaded.audit.any((e) => e.detail == 'kritik-pin'), isTrue);
        expect(reloaded.audit.where((e) => !Pos.isCriticalAudit(e)).length,
            Pos.ordinaryAuditLimit);

        final memory = MemoryStoreRepository();
        final source = Pos(repository: memory);
        source.audit = List<Audit>.from(reloaded.audit);
        source.save();
        await source.flush();
        final payload = memory.value!;

        final target = Pos(repository: MemoryStoreRepository());
        expect(await target.restoreBackup(payload), isTrue);
        expect(target.audit.any((e) => e.detail == 'kritik-iade'), isTrue);
        expect(target.audit.any((e) => e.detail == 'kritik-pin'), isTrue);
      } finally {
        await repository.close();
        await directory.delete(recursive: true);
      }
    });
  });

  group('Method-aware refunds', () {
    Pos sellOne(List<PaymentPart> Function(int price) payments, {int openingCash = 1000, bool openRegister = true}) {
      final pos = Pos(repository: MemoryStoreRepository());
      pos.staff.firstWhere((member) => member.name == 'Admin').setPin('8642');
      final product = pos.products.firstWhere((item) => item.price == 500);
      final table = pos.tables.first;
      expect(pos.add(table, product), isTrue);
      expect(pos.sendKitchen(table), isTrue);
      if (openRegister) expect(pos.openRegister(openingCash), isTrue);
      expect(pos.checkout(table, payments(product.price)), isTrue);
      return pos;
    }

    test('cash sale refund leaves the drawer once and nets cash totals', () async {
      final pos = sellOne((price) => [PaymentPart('Nakit', price, tendered: 1000)]);
      final session = pos.activeRegister!;
      expect(pos.expectedRegisterCash(session), 1500);
      expect(pos.refundSale(0, 200, 'Soğuk geldi', '8642'), isTrue);
      expect(pos.expectedRegisterCash(session), 1300);
      expect(pos.cashMovements.single.amount, 200);
      final refund = pos.sales.last;
      expect(refund.payments.single.method, 'Nakit');
      expect(refund.payments.single.amount, -200);
      final netCash = pos.sales.expand((sale) => sale.payments)
          .where((part) => part.method == 'Nakit').fold<int>(0, (a, part) => a + part.amount);
      expect(netCash, 300);
      expect(await pos.integrityCheck(), isEmpty);
    });

    test('card sale refund needs no open register and never touches cash', () async {
      final pos = sellOne((price) => [PaymentPart('Kart', price)], openRegister: false);
      expect(pos.activeRegister, isNull);
      expect(pos.refundSale(0, 500, 'Yanlış sipariş', '8642', returnStock: true), isTrue);
      expect(pos.cashMovements, isEmpty);
      expect(pos.sales.last.registerSessionId, isNull);
      expect(pos.sales.last.payments.single.method, 'Kart');
      final netCard = pos.sales.expand((sale) => sale.payments)
          .where((part) => part.method == 'Kart').fold<int>(0, (a, part) => a + part.amount);
      expect(netCard, 0);
      expect(pos.refundSale(0, 1, 'Tekrar', '8642'), isFalse);
      expect(await pos.integrityCheck(), isEmpty);
    });

    test('split payment refund returns cash first, then card, and survives reload', () async {
      final repository = MemoryStoreRepository();
      final pos = Pos(repository: repository);
      pos.staff.firstWhere((member) => member.name == 'Admin').setPin('8642');
      final product = pos.products.firstWhere((item) => item.price == 500);
      final table = pos.tables.first;
      expect(pos.add(table, product), isTrue);
      expect(pos.sendKitchen(table), isTrue);
      expect(pos.openRegister(1000), isTrue);
      expect(pos.checkout(table, [PaymentPart('Nakit', 200), PaymentPart('Kart', 300)]), isTrue);
      final session = pos.activeRegister!;
      expect(pos.expectedRegisterCash(session), 1200);

      expect(pos.refundSplit(0, 350), (cash: 200, card: 150));
      expect(pos.refundSale(0, 350, 'Kısmi', '8642'), isTrue);
      expect(pos.expectedRegisterCash(session), 1000);
      expect(pos.refundSplit(0, 150), (cash: 0, card: 150));
      expect(pos.refundSale(0, 150, 'Kalan', '8642'), isTrue);
      expect(pos.expectedRegisterCash(session), 1000);
      expect(pos.refundedByMethod(0, 'Nakit'), 200);
      expect(pos.refundedByMethod(0, 'Kart'), 300);
      expect(pos.remainingRefundable(0), 0);
      expect(pos.refundSale(0, 1, 'Mükerrer', '8642'), isFalse);
      await pos.flush();

      final restored = Pos(repository: repository);
      await restored.load();
      expect(restored.refundedByMethod(0, 'Kart'), 300);
      expect(restored.expectedRegisterCash(restored.activeRegister!), 1000);
      expect(await restored.integrityCheck(), isEmpty);
    });

    test('legacy İade refunds count as cash refunds', () {
      final pos = Pos(repository: MemoryStoreRepository());
      pos.sales.add(Sale('2026-11-27', '12:00', 'Admin', 1, 500, 0, [],
          [PaymentPart('Nakit', 300), PaymentPart('Kart', 200)]));
      pos.sales.add(Sale('2026-11-27', '12:30', 'Admin', 1, -100, 0, [],
          [PaymentPart('İade', -100)], isRefund: true, refundOfSaleIndex: 0));
      expect(pos.refundedByMethod(0, 'Nakit'), 100);
      expect(pos.refundSplit(0, 400), (cash: 200, card: 200));
    });
  });

  group('Calendar report periods (Baku business dates)', () {
    test('week starts on Monday and month/year boundaries are exclusive', () {
      // Sunday 29 Nov 2026, 23:59 Baku.
      final sunday = DateTime.utc(2026, 11, 29, 23, 59);
      expect(reportPeriodRange('today', sunday), (start: '2026-11-29', end: '2026-11-30'));
      expect(reportPeriodRange('week', sunday), (start: '2026-11-23', end: '2026-11-30'));
      expect(reportPeriodRange('month', sunday), (start: '2026-11-01', end: '2026-12-01'));
      expect(reportPeriodRange('year', sunday), (start: '2026-01-01', end: '2027-01-01'));
      expect(reportPeriodRange('30', sunday), (start: '2026-10-31', end: '2026-11-30'));
      final december = DateTime.utc(2026, 12, 31, 10);
      expect(reportPeriodRange('month', december), (start: '2026-12-01', end: '2027-01-01'));
      expect(reportPeriodRange('week', DateTime.utc(2026, 12, 1)), (start: '2026-11-30', end: '2026-12-07'));
      final range = reportPeriodRange('month', sunday);
      expect(inReportRange('2026-11-01', range), isTrue);
      expect(inReportRange('2026-11-29', range), isTrue);
      expect(inReportRange('2026-12-01', range), isFalse);
      expect(inReportRange('2026-10-31', range), isFalse);
    });

    test('a sale just after Baku midnight falls on the new business day', () {
      // 20:30 UTC on 30 Nov is 00:30 on 1 Dec in Baku.
      final instant = DateTime.utc(2026, 11, 30, 20, 30);
      final businessDay = dayKey(azWallTime(instant));
      expect(businessDay, '2026-12-01');
      expect(inReportRange(businessDay, reportPeriodRange('month', azWallTime(instant))), isTrue);
      expect(inReportRange(businessDay, reportPeriodRange('month', DateTime.utc(2026, 11, 30, 12))), isFalse);
    });
  });

  group('Reservation status changes', () {
    test('a cancelled reservation cannot be reopened onto a booked slot', () {
      final pos = Pos(repository: MemoryStoreRepository());
      final when = bakuWallTimeToUtc(azWallTime(azNow()).add(const Duration(days: 3)));
      ReservationRecord make(String id) => ReservationRecord(id: id, customerName: 'Müşteri $id',
          phone: '', dateTime: when.toIso8601String(), tableId: 5, guests: 2);
      final first = make('a');
      expect(pos.addReservation(first), isTrue);
      expect(pos.setReservationStatus(first, 'İptal'), isTrue);
      final second = make('b');
      expect(pos.addReservation(second), isTrue);
      expect(pos.setReservationStatus(first, 'Bekliyor'), isFalse);
      expect(first.status, 'İptal');
      expect(pos.setReservationStatus(second, 'İptal'), isTrue);
      expect(pos.setReservationStatus(first, 'Bekliyor'), isTrue);
    });
  });

  group('SQLite round trips keep timestamps and settings', () {
    test('timestamps do not shift on repeated restarts and timeout persists', () async {
      SharedPreferences.setMockInitialValues({});
      final directory = await Directory.systemTemp.createTemp('pos-timestamp-stability-');
      final databasePath = '${directory.path}/restaurant-pos.sqlite3';
      final backups = '${directory.path}/backups';
      var repository = SqliteStoreRepository(databasePath: databasePath, backupDirectoryPath: backups);
      try {
        final pos = Pos(repository: repository);
        expect(pos.stockChange(pos.products.first, 3), isTrue);
        expect(pos.openRegister(1000), isTrue);
        pos.setInactivityTimeoutMinutes(30);
        await pos.flush();
        final stockAt = pos.stockMovements.single.at;
        final openedAt = pos.registerSessions.single.openedAt;

        for (var restart = 0; restart < 3; restart++) {
          await repository.close();
          repository = SqliteStoreRepository(databasePath: databasePath, backupDirectoryPath: backups);
          final reloaded = Pos(repository: repository);
          await reloaded.load();
          expect(reloaded.stockMovements.single.at, stockAt, reason: 'restart $restart');
          expect(reloaded.registerSessions.single.openedAt, openedAt, reason: 'restart $restart');
          expect(reloaded.inactivityTimeoutMinutes, 30);
          reloaded.save();
          await reloaded.flush();
        }
      } finally {
        await repository.close();
        await directory.delete(recursive: true);
      }
    });
  });

  group('Product form edits', () {
    test('stock set from the product form is recorded in the stock ledger', () async {
      final pos = Pos(repository: MemoryStoreRepository());
      final original = pos.products.first;
      expect(pos.upsertProduct(Product(original.id, original.category, original.name,
          original.price, costPrice: 0, stock: original.stock + 10)), isTrue);
      final movement = pos.stockMovements.single;
      expect(movement.type, 'Giriş');
      expect(movement.quantity, 10);
      expect(pos.upsertProduct(Product('new', 'Tatlı', 'Baklava', 450, stock: 12)), isTrue);
      expect(pos.stockMovements.last.beforeStock, 0);
      expect(pos.stockMovements.last.afterStock, 12);
      expect(pos.upsertProduct(Product('bad', 'Tatlı', 'Fiyatsız', 0)), isFalse);
      expect(await pos.integrityCheck(), isEmpty);
    });
  });

  group('Kitchen bulk status and kitchen ticket', () {
    test('all items of a table change status together', () {
      final pos = Pos(repository: MemoryStoreRepository());
      final table = pos.tables.last;
      expect(pos.add(table, pos.products[0]), isTrue);
      expect(pos.add(table, pos.products[1]), isTrue);
      expect(pos.sendKitchen(table), isTrue);
      expect(pos.setKitchen(table, KitchenState.preparing), isTrue);
      expect(table.items.every((line) => line.kitchen == KitchenState.preparing), isTrue);
      expect(table.kitchen, KitchenState.preparing);
      expect(pos.setKitchenLine(table, table.items.first, KitchenState.ready), isTrue);
      expect(table.kitchen, KitchenState.preparing);
      expect(pos.setKitchen(table, KitchenState.ready), isTrue);
      expect(table.kitchen, KitchenState.ready);
      expect(pos.setKitchen(table, KitchenState.served), isTrue);
      expect(table.kitchen, KitchenState.served);
      expect(pos.setKitchen(table, KitchenState.ready), isFalse);
    });

    test('printing a kitchen ticket sends new items; reprint lists open items', () async {
      final pos = Pos(repository: MemoryStoreRepository());
      final table = pos.tables.last;
      expect(pos.add(table, pos.products[0]), isTrue);
      expect(pos.add(table, pos.products[0]), isTrue);
      expect(pos.add(table, pos.products[2]), isTrue);
      final lines = pos.kitchenTicketLines(table);
      expect(lines.map((line) => line.qty).fold<int>(0, (a, b) => a + b), 3);
      expect(pos.kitchenTicketPrinted(table), isTrue);
      expect(table.items.every((line) => line.sent && line.kitchen == KitchenState.queued), isTrue);
      expect(pos.audit.any((entry) => entry.detail.contains('mutfak fişi yazdırıldı')), isTrue);

      final again = pos.kitchenTicketLines(table);
      expect(again.length, table.items.length);
      expect(pos.kitchenTicketPrinted(table, reprint: true), isTrue);
      expect(pos.checkout(table, [PaymentPart('Kart', table.total)]), isTrue);

      final bytes = await ReceiptPrinter.buildKitchenTicketPdf(tableId: 20, staff: 'Ali',
          time: '29.11.2026 15:40', lines: const [KitchenTicketLine('Tavuk dürüm ə ş ğ', 2)]);
      expect(String.fromCharCodes(bytes.take(4)), '%PDF');
    });

    test('a waiter can print a kitchen ticket but the kitchen role cannot', () {
      final pos = Pos(repository: MemoryStoreRepository());
      expect(pos.addStaff('Murad', 'Garson', null), isTrue);
      expect(pos.addStaff('Aynur', 'Mutfak', '5729'), isTrue);
      final table = pos.tables.first;
      expect(pos.add(table, pos.products[0]), isTrue);
      final cook = pos.staff.singleWhere((member) => member.name == 'Aynur');
      expect(pos.loginAsStaff(cook, pin: '5729'), isTrue);
      expect(pos.kitchenTicketPrinted(table), isFalse);
      expect(table.items.single.sent, isFalse);
      final waiter = pos.staff.singleWhere((member) => member.name == 'Murad');
      expect(pos.loginAsStaff(waiter), isTrue);
      expect(pos.kitchenTicketPrinted(table), isTrue);
      expect(table.items.single.sent, isTrue);
    });
  });

  group('Staff editing', () {
    test('role and PIN can be changed; waiter to cashier requires a PIN', () {
      final pos = Pos(repository: MemoryStoreRepository());
      expect(pos.addStaff('Elvin', 'Garson', null), isTrue);
      final member = pos.staff.singleWhere((item) => item.name == 'Elvin');
      expect(pos.updateStaff(member, 'Kasiyer', null), isFalse);
      expect(pos.updateStaff(member, 'Kasiyer', '1234'), isFalse);
      expect(pos.updateStaff(member, 'Kasiyer', '4826'), isTrue);
      expect(member.role, 'Kasiyer');
      expect(member.pinRequired, isTrue);
      expect(member.verifyPin('4826'), isTrue);
      expect(pos.updateStaff(member, 'Mutfak', ''), isTrue);
      expect(member.verifyPin('4826'), isTrue);
      expect(pos.loginAsStaff(member, pin: '4826'), isTrue);
      expect(pos.isKitchenStaff, isTrue);
      expect(pos.updateStaff(member, 'Garson', null), isFalse);
      final admin = pos.staff.singleWhere((item) => item.name == 'Admin');
      expect(pos.updateStaff(admin, 'Garson', null), isFalse);
    });
  });
}
