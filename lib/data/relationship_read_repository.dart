import 'package:drift/drift.dart';

import '../domain/relationship.dart';
import 'app_database.dart';

enum RelationshipCategory { mutual, followingOnly, followerOnly, unknown }

enum AccountManualStatus { none, inactive, deleted }

enum AccountSort { usernameAscending, usernameDescending, recentlyObserved }

final class RelationshipRow {
  const RelationshipRow({
    required this.username,
    required this.category,
    required this.followersCoverage,
    required this.followingCoverage,
    required this.followersCoverageImportId,
    required this.followingCoverageImportId,
    required this.followersAbsenceImportId,
    required this.followingAbsenceImportId,
    this.ignored = false,
    this.keepFollowing = false,
    this.manualStatus = AccountManualStatus.none,
    this.note = '',
    this.firstObservedImportId,
    this.lastObservedImportId,
  });

  final String username;
  final RelationshipCategory category;
  final Coverage followersCoverage;
  final Coverage followingCoverage;
  final int? followersCoverageImportId;
  final int? followingCoverageImportId;
  final int? followersAbsenceImportId;
  final int? followingAbsenceImportId;
  final bool ignored;
  final bool keepFollowing;
  final AccountManualStatus manualStatus;
  final String note;
  final int? firstObservedImportId;
  final int? lastObservedImportId;
}

final class RelationshipPage {
  const RelationshipPage({required this.totalCount, required this.rows});
  final int totalCount;
  final List<RelationshipRow> rows;
}

final class RelationshipCounts {
  const RelationshipCounts({
    required this.mutual,
    required this.followingOnly,
    required this.followerOnly,
    required this.unknown,
  });

  final int mutual;
  final int followingOnly;
  final int followerOnly;
  final int unknown;
}

/// Stable canonical ordering; search is a literal, case-insensitive substring.
final class RelationshipReadRepository {
  const RelationshipReadRepository(this.db);
  final AppDatabase db;

  static const _followers = 'followers';
  static const _following = 'following';

  String get _categoryExpression =>
      '''CASE
    WHEN EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_followers' AND x.status='present')
     AND EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_following' AND x.status='present') THEN 'mutual'
    WHEN EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_following' AND x.status='present')
     AND EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_followers' AND x.status='absent') THEN 'followingOnly'
    WHEN EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_followers' AND x.status='present')
     AND EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_following' AND x.status='absent') THEN 'followerOnly'
    WHEN EXISTS(SELECT 1 FROM relationship_states x WHERE x.account_id=a.id AND x.status='present') THEN 'unknown'
    ELSE NULL END''';

  Future<RelationshipPage> page({
    String? search,
    RelationshipCategory? category,
    bool includeIgnored = true,
    bool includeKeepFollowing = true,
    bool includeDeleted = true,
    AccountManualStatus? manualStatus,
    AccountSort sort = AccountSort.usernameAscending,
    int limit = 50,
    int offset = 0,
  }) async {
    if (limit < 1 || limit > 500 || offset < 0) {
      throw ArgumentError('Invalid page bounds');
    }
    return db.transaction(() async {
      final (where, vars) = _filters(
        search,
        category,
        includeIgnored,
        includeKeepFollowing,
        includeDeleted,
        manualStatus,
      );
      final count = await db
          .customSelect(
            'SELECT COUNT(*) AS n FROM observed_accounts a $where',
            variables: vars,
          )
          .getSingle();
      final rows = await db
          .customSelect(
            '''
        SELECT a.canonical_username AS username, ($_categoryExpression) AS category,
          (SELECT s.coverage FROM import_sides s WHERE s.side='$_followers' ORDER BY s.import_id DESC LIMIT 1) AS fc,
          (SELECT s.import_id FROM import_sides s WHERE s.side='$_followers' ORDER BY s.import_id DESC LIMIT 1) AS fci,
          (SELECT s.coverage FROM import_sides s WHERE s.side='$_following' ORDER BY s.import_id DESC LIMIT 1) AS gc,
          (SELECT s.import_id FROM import_sides s WHERE s.side='$_following' ORDER BY s.import_id DESC LIMIT 1) AS gci,
          (SELECT x.latest_complete_absence_import_id FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_followers') AS fai,
           (SELECT x.latest_complete_absence_import_id FROM relationship_states x WHERE x.account_id=a.id AND x.side='$_following') AS gai,
           COALESCE((SELECT p.ignored FROM account_preferences p WHERE p.account_id=a.id), 0) AS ignored,
           COALESCE((SELECT p.keep_following FROM account_preferences p WHERE p.account_id=a.id), 0) AS keep_following,
           COALESCE((SELECT p.manual_status FROM account_preferences p WHERE p.account_id=a.id), 'none') AS manual_status,
           COALESCE((SELECT p.note FROM account_preferences p WHERE p.account_id=a.id), '') AS note,
           a.first_seen_import_id AS first_observed,
           (SELECT MAX(e.import_id) FROM import_entries e WHERE e.account_id=a.id) AS last_observed
        FROM observed_accounts a $where
         ORDER BY ${switch (sort) {
              AccountSort.usernameAscending => 'a.canonical_username ASC, a.id ASC',
              AccountSort.usernameDescending => 'a.canonical_username DESC, a.id DESC',
              AccountSort.recentlyObserved => 'a.first_seen_import_id DESC, a.canonical_username ASC',
            }} LIMIT ? OFFSET ?
      ''',
            variables: [
              ...vars,
              Variable.withInt(limit),
              Variable.withInt(offset),
            ],
          )
          .get();
      Coverage cov(Object? value) => value == 'complete'
          ? Coverage.complete
          : value == 'partial'
          ? Coverage.partial
          : Coverage.missing;
      return RelationshipPage(
        totalCount: count.read<int>('n'),
        rows: List.unmodifiable(
          rows.map(
            (row) => RelationshipRow(
              username: row.read<String>('username'),
              category: RelationshipCategory.values.byName(
                row.read<String>('category'),
              ),
              followersCoverage: cov(row.data['fc']),
              followingCoverage: cov(row.data['gc']),
              followersCoverageImportId: row.data['fci'] as int?,
              followingCoverageImportId: row.data['gci'] as int?,
              followersAbsenceImportId: row.data['fai'] as int?,
              followingAbsenceImportId: row.data['gai'] as int?,
              ignored: row.read<int>('ignored') != 0,
              keepFollowing: row.read<int>('keep_following') != 0,
              manualStatus: AccountManualStatus.values.byName(
                row.read<String>('manual_status'),
              ),
              note: row.read<String>('note'),
              firstObservedImportId: row.data['first_observed'] as int?,
              lastObservedImportId: row.data['last_observed'] as int?,
            ),
          ),
        ),
      );
    });
  }

  Future<RelationshipCounts> counts({
    String? search,
    bool includeIgnored = true,
    bool includeKeepFollowing = true,
    bool includeDeleted = true,
    AccountManualStatus? manualStatus,
  }) async {
    final (where, vars) = _filters(
      search,
      null,
      includeIgnored,
      includeKeepFollowing,
      includeDeleted,
      manualStatus,
    );
    final row = await db.customSelect('''
      SELECT
        SUM(CASE WHEN c='mutual' THEN 1 ELSE 0 END) AS mutual,
        SUM(CASE WHEN c='followingOnly' THEN 1 ELSE 0 END) AS following_only,
        SUM(CASE WHEN c='followerOnly' THEN 1 ELSE 0 END) AS follower_only,
        SUM(CASE WHEN c='unknown' THEN 1 ELSE 0 END) AS unknown
      FROM (SELECT ($_categoryExpression) AS c FROM observed_accounts a $where)
    ''', variables: vars).getSingle();
    return RelationshipCounts(
      mutual: row.read<int?>('mutual') ?? 0,
      followingOnly: row.read<int?>('following_only') ?? 0,
      followerOnly: row.read<int?>('follower_only') ?? 0,
      unknown: row.read<int?>('unknown') ?? 0,
    );
  }

  Future<void> setAccountPreferences(
    String username, {
    bool? ignored,
    bool? keepFollowing,
    AccountManualStatus? manualStatus,
    String? note,
  }) async {
    if (ignored == null &&
        keepFollowing == null &&
        manualStatus == null &&
        note == null) {
      return;
    }
    await db.transaction(() async {
      final account =
          await (db.select(db.observedAccounts)..where(
                (a) => a.canonicalUsername.equals(username.toLowerCase()),
              ))
              .getSingleOrNull();
      if (account == null) throw ArgumentError.value(username, 'username');
      final prior = await (db.select(
        db.accountPreferences,
      )..where((p) => p.accountId.equals(account.id))).getSingleOrNull();
      await db
          .into(db.accountPreferences)
          .insertOnConflictUpdate(
            AccountPreferencesCompanion(
              accountId: Value(account.id),
              ignored: ignored == null
                  ? Value(prior?.ignored ?? false)
                  : Value(ignored),
              keepFollowing: keepFollowing == null
                  ? Value(prior?.keepFollowing ?? false)
                  : Value(keepFollowing),
              manualStatus: manualStatus == null
                  ? Value(prior?.manualStatus ?? 'none')
                  : Value(manualStatus.name),
              note: note == null ? Value(prior?.note ?? '') : Value(note),
            ),
          );
    });
  }

  (String, List<Variable<Object>>) _filters(
    String? search,
    RelationshipCategory? category,
    bool includeIgnored,
    bool includeKeepFollowing,
    bool includeDeleted,
    AccountManualStatus? manualStatus,
  ) {
    final clauses = <String>[];
    final vars = <Variable<Object>>[];
    if (search != null && search.isNotEmpty) {
      clauses.add('instr(lower(a.canonical_username), lower(?)) > 0');
      vars.add(Variable.withString(search));
    }
    if (category != null) {
      clauses.add('($_categoryExpression) = ?');
      vars.add(Variable.withString(category.name));
    } else {
      clauses.add('($_categoryExpression) IS NOT NULL');
    }
    if (!includeIgnored) {
      clauses.add(
        "COALESCE((SELECT p.ignored FROM account_preferences p WHERE p.account_id=a.id), 0)=0",
      );
    }
    if (!includeKeepFollowing) {
      clauses.add(
        "COALESCE((SELECT p.keep_following FROM account_preferences p WHERE p.account_id=a.id), 0)=0",
      );
    }
    if (!includeDeleted) {
      clauses.add(
        "COALESCE((SELECT p.manual_status FROM account_preferences p WHERE p.account_id=a.id), 'none') != 'deleted'",
      );
    }
    if (manualStatus != null) {
      clauses.add(
        "COALESCE((SELECT p.manual_status FROM account_preferences p WHERE p.account_id=a.id), 'none') = ?",
      );
      vars.add(Variable.withString(manualStatus.name));
    }
    return (clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}', vars);
  }
}
