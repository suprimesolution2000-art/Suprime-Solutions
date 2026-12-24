import 'dart:async';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../database/app_database.dart';
import '../models/customer_model.dart';
import '../../services/sync/sync_service.dart';

class CustomerRepository {
  final AppDatabase _db = AppDatabase.instance;

  // Auto-heal customers from local invoices
  Future<int> recoverCustomersFromInvoices() async {
    final db = await _db.database;
    final allSettings = await db.query('app_settings');
    final activeTombstones = allSettings
        .where((r) => (r['key'] as String).startsWith('deleted_customer_'))
        .map((r) => (r['key'] as String).replaceFirst('deleted_customer_', ''))
        .toSet();

    final invoices = await db.query('invoices', columns: ['customer_json']);
    int recovered = 0;
    for (final invRow in invoices) {
      try {
        final custJson = invRow['customer_json'] as String?;
        if (custJson != null && custJson.isNotEmpty) {
          final custMap = jsonDecode(custJson);
          final cust = CustomerModel.fromMap(Map<String, dynamic>.from(custMap));
          if (cust.name.trim().isNotEmpty) {
            // Do NOT resurrect if tombstoned as deleted
            if (activeTombstones.contains(cust.uuid)) continue;
            // Check if customer exists in DB and was soft-deleted (active == 0)
            final existing = await db.query('customers', where: 'uuid = ?', whereArgs: [cust.uuid], limit: 1);
            if (existing.isNotEmpty && (existing.first['active'] == 0 || existing.first['active'] == 'false')) {
              continue;
            }
            final isNew = existing.isEmpty;
            await saveCustomer(cust);
            if (isNew) {
              recovered++;
            }
          }
        }
      } catch (_) {}
    }
    if (recovered > 0) {
      await recalculateCustomerBalances();
    }
    return recovered;
  }

  Future<List<CustomerModel>> getAllCustomers({String? searchQuery}) async {
    final db = await _db.database;
    List<Map<String, dynamic>> results;

    // Auto-heal if customers table is empty but local invoices exist
    final count = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM customers')) ?? 0;
    if (count == 0) {
      await recoverCustomersFromInvoices();
    }

    if (searchQuery != null && searchQuery.trim().isNotEmpty) {
      final query = '%${searchQuery.trim()}%';
      results = await db.rawQuery('''
        SELECT * FROM customers 
        WHERE (active = 1 OR active IS NULL OR active = 'true') AND (
          name LIKE ? OR 
          business_name LIKE ? OR 
          phone LIKE ? OR 
          gstin LIKE ?
        )
        ORDER BY name ASC
      ''', [query, query, query, query]);
    } else {
      results = await db.query(
        'customers',
        where: "active = 1 OR active IS NULL OR active = 'true'",
        orderBy: 'name ASC',
      );
    }

    return results.map((m) => CustomerModel.fromMap(m)).toList();
  }

  Future<CustomerModel?> getCustomerByUuid(String uuid) async {
    final db = await _db.database;
    final results = await db.query(
      'customers',
      where: 'uuid = ?',
      whereArgs: [uuid],
      limit: 1,
    );
    if (results.isEmpty) return null;
    return CustomerModel.fromMap(results.first);
  }

  Future<CustomerModel?> findCustomerByPhone(String phone) async {
    if (phone.trim().isEmpty) return null;
    final db = await _db.database;
    final results = await db.query(
      'customers',
      where: 'phone = ? AND active = 1',
      whereArgs: [phone.trim()],
      limit: 1,
    );
    if (results.isEmpty) return null;
    return CustomerModel.fromMap(results.first);
  }

  Future<CustomerModel?> getCustomerByName(String name) async {
    if (name.trim().isEmpty) return null;
    final db = await _db.database;
    final results = await db.query(
      'customers',
      where: 'LOWER(name) = ?',
      whereArgs: [name.trim().toLowerCase()],
      limit: 1,
    );
    if (results.isEmpty) return null;
    return CustomerModel.fromMap(results.first);
  }

  Future<void> saveCustomer(CustomerModel customer, {bool preserveInactive = false, bool preserveBalancesIfZero = false}) async {
    final db = await _db.database;
    if (customer.uuid.isNotEmpty) {
      final existingByUuid = await db.query(
        'customers',
        where: 'uuid = ?',
        whereArgs: [customer.uuid],
        limit: 1,
      );
      if (existingByUuid.isNotEmpty) {
        final existingActive = existingByUuid.first['active'];
        final map = customer.toMap();
        final isInactive = (preserveInactive && (existingActive == 0 || existingActive == 'false')) || !customer.active;
        if (isInactive) {
          map['active'] = 0;
        } else {
          map['active'] = 1;
          await db.delete('app_settings', where: 'key = ?', whereArgs: ['deleted_customer_${customer.uuid}']);
        }
        // DATA-13: Preserve existing balances if caller passed zeroed profile values
        final existingDue = double.tryParse(existingByUuid.first['outstanding_balance']?.toString() ?? '') ?? 0.0;
        final existingBilled = double.tryParse(existingByUuid.first['total_billed']?.toString() ?? '') ?? 0.0;
        final existingPaid = double.tryParse(existingByUuid.first['total_paid']?.toString() ?? '') ?? 0.0;
        if (customer.totalBilled == 0.0 && customer.totalPaid == 0.0 && customer.outstandingBalance == 0.0) {
          map['outstanding_balance'] = existingDue;
          map['total_billed'] = existingBilled;
          map['total_paid'] = existingPaid;
        }
        await db.update(
          'customers',
          map,
          where: 'uuid = ?',
          whereArgs: [customer.uuid],
        );
        return;
      }
    }

    if (customer.name.trim().isNotEmpty) {
      final existingByName = await db.query(
        'customers',
        where: 'LOWER(name) = ?',
        whereArgs: [customer.name.trim().toLowerCase()],
        limit: 1,
      );
      if (existingByName.isNotEmpty) {
        final existingUuid = existingByName.first['uuid'] as String;
        final existingPhone = (existingByName.first['phone'] as String? ?? '').trim();
        final newPhone = customer.phone.trim();
        final existingGstin = (existingByName.first['gstin'] as String? ?? '').trim();
        final newGstin = customer.gstin.trim();

        final bool isMatch = (existingPhone.isNotEmpty && newPhone.isNotEmpty && existingPhone == newPhone) ||
            (existingGstin.isNotEmpty && newGstin.isNotEmpty && existingGstin.toLowerCase() == newGstin.toLowerCase()) ||
            (existingPhone.isEmpty && newPhone.isEmpty && existingGstin.isEmpty && newGstin.isEmpty);

        if (isMatch) {
          final existingActive = existingByName.first['active'];
          final updatedMap = customer.toMap();
          updatedMap['uuid'] = existingUuid; // Preserve existing customer UUID for relational integrity
          final isInactive = (preserveInactive && (existingActive == 0 || existingActive == 'false')) || !customer.active;
          if (isInactive) {
            updatedMap['active'] = 0;
          } else {
            updatedMap['active'] = 1;
            await db.delete('app_settings', where: 'key = ?', whereArgs: ['deleted_customer_$existingUuid']);
          }
          final existingDue = double.tryParse(existingByName.first['outstanding_balance']?.toString() ?? '') ?? 0.0;
          final existingBilled = double.tryParse(existingByName.first['total_billed']?.toString() ?? '') ?? 0.0;
          final existingPaid = double.tryParse(existingByName.first['total_paid']?.toString() ?? '') ?? 0.0;
          if ((preserveBalancesIfZero || customer.outstandingBalance == 0.0) && existingDue > 0.0) {
            updatedMap['outstanding_balance'] = existingDue;
            updatedMap['total_billed'] = existingBilled;
            updatedMap['total_paid'] = existingPaid;
          }
          await db.update(
            'customers',
            updatedMap,
            where: 'uuid = ?',
            whereArgs: [existingUuid],
          );
          return;
        }
      }
    }

    // Check if there's a deleted tombstone before inserting
    final tombstones = await db.query('app_settings', where: 'key = ?', whereArgs: ['deleted_customer_${customer.uuid}']);
    final map = customer.toMap();
    if (preserveInactive && tombstones.isNotEmpty) {
      map['active'] = 0;
    } else {
      map['active'] = 1;
      await db.delete('app_settings', where: 'key = ?', whereArgs: ['deleted_customer_${customer.uuid}']);
    }

    await db.insert(
      'customers',
      map,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Dynamically computes and updates the true financial totals (totalBilled, totalPaid, outstandingBalance)
  /// directly from local active invoices and payments.
  Future<void> recalculateCustomerBalances({String? targetCustomerUuid}) async {
    final db = await _db.database;

    // Fetch all active invoices (excluding cancelled and temporary bills)
    final invoices = await db.query(
      'invoices',
      columns: ['customer_json', 'grand_total', 'total_paid', 'balance_due', 'status'],
      where: "status != 'cancelled' AND (invoice_type IS NULL OR invoice_type != 'temporary')",
    );

    final Map<String, double> billedByUuid = {};
    final Map<String, double> paidByUuid = {};
    final Map<String, double> dueByUuid = {};

    // Legacy bills without UUID matched strictly by combined phone and name
    final Map<String, double> billedByLegacy = {};
    final Map<String, double> paidByLegacy = {};
    final Map<String, double> dueByLegacy = {};

    for (final inv in invoices) {
      final rawCust = inv['customer_json'] as String?;
      if (rawCust == null || rawCust.isEmpty) continue;
      try {
        final custMap = jsonDecode(rawCust);
        final uuid = (custMap['uuid'] ?? '').toString().trim();
        final phone = (custMap['phone'] ?? '').toString().trim();
        final name = (custMap['name'] ?? '').toString().trim().toLowerCase();

        final grandTotal = double.tryParse(inv['grand_total']?.toString() ?? '') ?? 0.0;
        final totalPaid = double.tryParse(inv['total_paid']?.toString() ?? '') ?? 0.0;
        final balanceDue = double.tryParse(inv['balance_due']?.toString() ?? '') ?? 0.0;

        if (uuid.isNotEmpty) {
          billedByUuid[uuid] = (billedByUuid[uuid] ?? 0.0) + grandTotal;
          paidByUuid[uuid] = (paidByUuid[uuid] ?? 0.0) + totalPaid;
          dueByUuid[uuid] = (dueByUuid[uuid] ?? 0.0) + balanceDue;
        } else if (phone.isNotEmpty && name.isNotEmpty) {
          final legKey = '$phone|$name';
          billedByLegacy[legKey] = (billedByLegacy[legKey] ?? 0.0) + grandTotal;
          paidByLegacy[legKey] = (paidByLegacy[legKey] ?? 0.0) + totalPaid;
          dueByLegacy[legKey] = (dueByLegacy[legKey] ?? 0.0) + balanceDue;
        }
      } catch (_) {}
    }

    // Query recorded payments to account for standalone / direct payments (DATA-12)
    final paymentRows = await db.query(
      'payments',
      columns: ['customer_id', 'amount'],
    );
    final Map<String, double> paymentsByCustomer = {};
    for (final p in paymentRows) {
      final cId = (p['customer_id'] ?? '').toString().trim();
      final amt = double.tryParse(p['amount']?.toString() ?? '') ?? 0.0;
      if (cId.isNotEmpty) {
        paymentsByCustomer[cId] = (paymentsByCustomer[cId] ?? 0.0) + amt;
      }
    }

    final customerRows = targetCustomerUuid != null
        ? await db.query('customers', where: 'uuid = ?', whereArgs: [targetCustomerUuid])
        : await db.query('customers');

    final batch = db.batch();
    for (final c in customerRows) {
      final uuid = (c['uuid'] ?? '').toString().trim();
      final phone = (c['phone'] ?? '').toString().trim();
      final name = (c['name'] ?? '').toString().trim().toLowerCase();

      double? liveBilled;
      double? livePaid;
      double? liveDue;

      final hasActiveInvoice = uuid.isNotEmpty && billedByUuid.containsKey(uuid);
      final hasLegacyInvoice = phone.isNotEmpty && name.isNotEmpty && billedByLegacy.containsKey('$phone|$name');

      if (hasActiveInvoice) {
        liveBilled = billedByUuid[uuid];
        livePaid = paidByUuid[uuid];
        liveDue = dueByUuid[uuid];
      } else if (hasLegacyInvoice) {
        liveBilled = billedByLegacy['$phone|$name'];
        livePaid = paidByLegacy['$phone|$name'];
        liveDue = dueByLegacy['$phone|$name'];
      }

      final hasLocalPayments = uuid.isNotEmpty && paymentsByCustomer.containsKey(uuid);

      // Check if customer ever had invoices on this device
      bool everHadInvoices = hasActiveInvoice || hasLegacyInvoice;
      if (!everHadInvoices && uuid.isNotEmpty) {
        final anyInv = await db.query(
          'invoices',
          columns: ['uuid'],
          where: 'customer_id = ? OR customer_json LIKE ?',
          whereArgs: [uuid, '%"uuid":"$uuid"%'],
          limit: 1,
        );
        everHadInvoices = anyInv.isNotEmpty;
      }

      // DATA-12: If customer has never had invoices or payments on this device,
      // preserve their existing opening/server balance instead of wiping to 0.0
      if (!everHadInvoices && !hasLocalPayments) {
        continue;
      }

      final cleanBilled = (liveBilled ?? 0.0).clamp(0.0, double.infinity);
      final rawPaid = paymentsByCustomer[uuid] ?? (livePaid ?? 0.0);
      final cleanPaid = rawPaid.clamp(0.0, double.infinity);
      final rawDue = liveDue ?? (cleanBilled - cleanPaid);
      final cleanDue = (rawDue <= 0.005 ? 0.0 : rawDue).clamp(0.0, double.infinity);

      batch.update(
        'customers',
        {
          'total_billed': cleanBilled,
          'total_paid': cleanPaid,
          'outstanding_balance': cleanDue,
        },
        where: 'uuid = ?',
        whereArgs: [uuid],
      );
    }
    await batch.commit(noResult: true);
  }

  Future<void> updateCustomerBalance(String customerUuid, double amountAdded, double paymentDeducted) async {
    final db = await _db.database;
    await db.rawUpdate('''
      UPDATE customers 
      SET 
        total_billed = MAX(0.0, COALESCE(total_billed, 0) + ?),
        total_paid = MAX(0.0, COALESCE(total_paid, 0) + ?),
        outstanding_balance = MAX(0.0, COALESCE(outstanding_balance, 0) + ? - ?)
      WHERE uuid = ?
    ''', [amountAdded, paymentDeducted, amountAdded, paymentDeducted, customerUuid]);
  }

  Future<void> deleteCustomer(String customerUuid) async {
    final db = await _db.database;
    await db.transaction((txn) async {
      await txn.insert(
        'app_settings',
        {'key': 'deleted_customer_$customerUuid', 'value': DateTime.now().toIso8601String()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await txn.update(
        'customers',
        {'active': 0},
        where: 'uuid = ?',
        whereArgs: [customerUuid],
      );
    });

    try {
      await SyncService.instance.checkPendingQueue();
      unawaited(SyncService.instance.synchronize(forceFullSync: false));
    } catch (_) {}
  }
}
