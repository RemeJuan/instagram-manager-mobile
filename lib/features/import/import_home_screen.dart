import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kinship_mobile/app/kinship_theme.dart';
import 'package:kinship_mobile/data/import_repository.dart';
import 'package:kinship_mobile/data/import_review_repository.dart';
import 'package:kinship_mobile/data/relationship_read_repository.dart';
import 'package:kinship_mobile/domain/relationship.dart';
import 'package:kinship_mobile/features/import/import_workspace.dart';
import 'package:kinship_mobile/import/import_preview.dart';
import 'package:kinship_mobile/l10n/app_localizations.dart';
import 'package:kinship_mobile/features/pro/pro_screen.dart';
import 'package:kinship_mobile/purchases/purchase_gateway.dart';
import 'package:kinship_mobile/purchases/capability_policy.dart';

const _pageSize = 30;
const _prefetchDistance = 480.0;
const _ink = KinshipColors.ink;

typedef _AccountFilters = ({
  bool includeIgnored,
  bool includeKeepFollowing,
  bool includeDeleted,
  AccountManualStatus? manualStatus,
  AccountSort sort,
});

const _defaultAccountFilters = (
  includeIgnored: false,
  includeKeepFollowing: false,
  includeDeleted: false,
  manualStatus: null,
  sort: AccountSort.usernameAscending,
);

String _statusLabel(AppLocalizations l, AccountManualStatus? status) =>
    switch (status) {
      null => l.accountStatusAll,
      AccountManualStatus.none => l.accountStatusNone,
      AccountManualStatus.inactive => l.accountStatusDeactivated,
      AccountManualStatus.deleted => l.accountStatusDeleted,
    };

/// Local Stage 4 surface. Does not own storage, file access or URL launching.
class ImportHomeScreen extends StatefulWidget {
  const ImportHomeScreen({
    super.key,
    required this.workspace,
    required this.review,
    required this.read,
    required this.openProfile,
    this.purchaseGateway,
  });

  final ImportWorkspace workspace;
  final ImportReviewRepository review;
  final RelationshipReadRepository read;
  final Future<bool> Function(Uri) openProfile;
  final PurchaseGateway? purchaseGateway;

  @override
  State<ImportHomeScreen> createState() => _ImportHomeScreenState();
}

class _ImportHomeScreenState extends State<ImportHomeScreen> {
  AppLocalizations get l => AppLocalizations.of(context)!;
  ParsedImport? _preview;
  final _choices = <RelationshipSide, Coverage>{};
  final _proposals = <RelationshipSide, AbsenceReviewProposal>{};
  final _counts = <RelationshipCategory, int?>{};
  final _homeCounts = <RelationshipCategory, int?>{};
  final _rows = <RelationshipRow>[];
  final _search = TextEditingController();
  final _accountScroll = ScrollController();
  RelationshipCategory? _category;
  _AccountFilters _filters = _defaultAccountFilters;
  int? _revision;
  int _total = 0;
  String _committedSearch = '';
  int _queryVersion = 0;
  int _homeCountsVersion = 0;
  int _entitlementVersion = 0;
  PurchaseSnapshot _entitlement = const PurchaseSnapshot(
    EntitlementState.unknown,
  );
  StreamSubscription<PurchaseSnapshot>? _purchaseUpdates;
  int _tab = 0;
  bool _busy = false;
  bool _loadingRows = false;
  bool _hasMoreRows = false;
  bool _rowLoadFailed = false;
  bool _trimmedFreeSample = false;
  bool _reviewReady = false;
  ModalRoute<dynamic>? _evidenceRoute;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _category = RelationshipCategory.mutual;
    _accountScroll.addListener(_maybeLoadMore);
    final gateway = widget.purchaseGateway;
    if (gateway != null) {
      _purchaseUpdates = gateway.updates.listen(_applyEntitlement);
      _refreshEntitlement();
    }
    _refreshHomeCounts();
    _reloadDashboard();
  }

  CapabilityPolicy get _capabilities => CapabilityPolicy(_entitlement);
  bool get _fullLists => _capabilities.canViewCompleteLists;

  void _applyEntitlement(PurchaseSnapshot snapshot) {
    if (!mounted) return;
    _entitlementVersion++;
    if (!snapshot.isPro) {
      final route = _evidenceRoute;
      _evidenceRoute = null;
      if (route != null && route.isActive) {
        route.navigator?.removeRoute(route);
      }
    }
    final previous = _fullLists;
    setState(() {
      _entitlement = snapshot;
      if (!snapshot.isPro) {
        _category ??= RelationshipCategory.mutual;
        _search.clear();
        _committedSearch = '';
      } else if (!previous) {
        _category = null;
      }
    });
    _reloadDashboard();
  }

  Future<void> _refreshEntitlement() async {
    final gateway = widget.purchaseGateway;
    if (gateway == null) return;
    final version = _entitlementVersion;
    try {
      final snapshot = await gateway.customerInfo();
      if (mounted && version == _entitlementVersion) {
        _applyEntitlement(snapshot);
      }
    } on Object {
      if (mounted && version == _entitlementVersion) {
        _applyEntitlement(const PurchaseSnapshot(EntitlementState.unknown));
      }
    }
  }

  @override
  void dispose() {
    _queryVersion++;
    _purchaseUpdates?.cancel();
    _search.dispose();
    _accountScroll.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
      _preview = null;
      _reviewReady = false;
      _proposals.clear();
      _choices.clear();
    });
    try {
      final parsed = await widget.workspace.pickAndParse();
      if (!mounted || parsed == null) return; // Cancellation needs no warning.
      setState(() {
        _preview = parsed;
        for (final side in parsed.sides.keys) {
          _choices[side] = Coverage.partial;
        }
      });
    } on ImportWorkspaceException catch (error) {
      if (mounted) setState(() => _notice = _inputMessage(error.code));
    } on ImportException catch (error) {
      if (mounted) setState(() => _notice = _inputMessage(error.code));
    } on Object {
      if (mounted) {
        setState(() => _notice = l.readExportFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _inputMessage(String code) => switch (code) {
    'input_size_exceeded' ||
    'compressed_limit_exceeded' ||
    'input_limit_exceeded' => l.exportTooLarge,
    'file_count_exceeded' ||
    'row_limit_exceeded' ||
    'expanded_limit_exceeded' => l.exportSafetyLimit,
    'no_relationship_data' => l.noRelationshipData,
    'cleanup_failed' => l.tempCleanupFailed,
    _ => l.exportValidationFailed,
  };

  void _choose(RelationshipSide side, Coverage coverage) {
    setState(() {
      _choices[side] = coverage;
      _reviewReady = false;
      _proposals.clear();
      _notice = null;
    });
  }

  Future<void> _reviewImport() async {
    final preview = _preview;
    if (_busy || preview == null) return;
    setState(() {
      _busy = true;
      _reviewReady = false;
      _proposals.clear();
      _notice = null;
    });
    try {
      final review = await widget.review.review(
        preview: preview,
        choices: Map.of(_choices),
        sides: _choices.entries
            .where((entry) => entry.value == Coverage.complete)
            .map((entry) => entry.key)
            .toSet(),
        sampleLimit: CapabilityPolicy.freeSampleLimit,
      );
      if (!mounted || _preview != preview) return;
      setState(() {
        _revision = review.expectedLatestImportId;
        _proposals.addAll(review.proposals);
        _reviewReady = true;
      });
    } on Object {
      if (mounted) {
        setState(() => _notice = l.prepareReviewFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirm() async {
    final preview = _preview;
    if (_busy || !_reviewReady || preview == null) return;
    setState(() {
      _busy = true;
      _reviewReady = false;
    });
    try {
      final outcome = await widget.review.commit(
        preview: preview,
        choices: Map.of(_choices),
        expectedLatestImportId: _revision,
      );
      if (!mounted) return;
      switch (outcome.status) {
        case CommitStatus.committed:
          setState(() {
            _preview = null;
            _notice = l.importSaved;
          });
          _refreshHomeCounts();
          await _reloadDashboard();
        case CommitStatus.replay:
          setState(() {
            _preview = null;
            _notice = l.importAlreadySaved;
          });
          _refreshHomeCounts();
          await _reloadDashboard();
        case CommitStatus.stale:
          setState(() {
            _proposals.clear();
            _notice = l.savedDataChanged;
          });
          _revision = null;
        case CommitStatus.rejected:
          setState(() => _notice = l.importRejected);
      }
    } on Object {
      if (mounted) {
        setState(() => _notice = l.importSaveFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Map<RelationshipCategory, int> _categoryCounts(RelationshipCounts counts) => {
    RelationshipCategory.mutual: counts.mutual,
    RelationshipCategory.followingOnly: counts.followingOnly,
    RelationshipCategory.followerOnly: counts.followerOnly,
    RelationshipCategory.unknown: counts.unknown,
  };

  Future<void> _refreshHomeCounts() async {
    final version = ++_homeCountsVersion;
    try {
      final counts = await widget.read.counts();
      if (!mounted || version != _homeCountsVersion) return;
      setState(() {
        _homeCounts
          ..clear()
          ..addAll(_categoryCounts(counts));
      });
    } on Object {
      // Home retains the last known counts; Accounts has its own retry state.
    }
  }

  Future<void> _reloadDashboard() async {
    final version = ++_queryVersion;
    setState(() {
      _loadingRows = true;
      _rowLoadFailed = false;
      _hasMoreRows = false;
      _trimmedFreeSample = false;
      _counts.clear();
      _rows.clear();
      _total = 0;
    });
    if (_accountScroll.hasClients) _accountScroll.jumpTo(0);
    await _loadRows(version: version, offset: 0);
  }

  Future<void> _loadRows({required int version, required int offset}) async {
    final full = _fullLists;
    final search = full ? _committedSearch : '';
    final category = full
        ? _category
        : (_category ?? RelationshipCategory.mutual);
    final limit = full ? _pageSize : CapabilityPolicy.freeSampleLimit;
    final filters = _filters;
    final includeDeleted =
        filters.includeDeleted ||
        filters.manualStatus == AccountManualStatus.deleted;
    final read = widget.read;
    bool current() => mounted && version == _queryVersion && full == _fullLists;
    try {
      RelationshipCounts? counts;
      if (offset == 0) {
        counts = await read.counts(
          search: search,
          includeIgnored: filters.includeIgnored,
          includeKeepFollowing: filters.includeKeepFollowing,
          includeDeleted: includeDeleted,
          manualStatus: filters.manualStatus,
        );
        if (!current()) return;
      }
      final page = await read.page(
        category: category,
        search: search,
        limit: limit,
        offset: offset,
        includeIgnored: !full || filters.includeIgnored,
        includeKeepFollowing: !full || filters.includeKeepFollowing,
        includeDeleted: !full || includeDeleted,
        manualStatus: full ? filters.manualStatus : null,
        sort: full ? filters.sort : AccountSort.usernameAscending,
      );
      if (!current()) return;
      // Free tools may rearrange or hide the fixed sample, never expose new rows.
      final batch = page.rows.take(limit);
      final rows = full ? batch : _filterSample(batch, filters);
      final total = !full && counts != null
          ? _categoryCounts(counts)[category] ?? 0
          : page.totalCount;
      setState(() {
        if (counts != null) {
          _counts
            ..clear()
            ..addAll(_categoryCounts(counts));
        }
        _rows.addAll(rows);
        _total = total;
        _trimmedFreeSample = !full && rows.length < batch.length;
        _hasMoreRows =
            full && page.rows.isNotEmpty && _rows.length < page.totalCount;
        _loadingRows = false;
      });
      _checkScrollAfterLayout();
    } on Object {
      if (current()) {
        setState(() {
          _rowLoadFailed = true;
          _loadingRows = false;
        });
      }
    }
  }

  List<RelationshipRow> _filterSample(
    Iterable<RelationshipRow> rows,
    _AccountFilters filters,
  ) {
    final visible = rows.where((row) {
      final status = row.manualStatus;
      return (filters.includeIgnored || !row.ignored) &&
          (filters.includeKeepFollowing || !row.keepFollowing) &&
          (filters.includeDeleted ||
              filters.manualStatus == AccountManualStatus.deleted ||
              status != AccountManualStatus.deleted) &&
          (filters.manualStatus == null || filters.manualStatus == status);
    }).toList();
    switch (filters.sort) {
      case AccountSort.usernameAscending:
        return visible;
      case AccountSort.usernameDescending:
        return visible.reversed.toList();
      case AccountSort.recentlyObserved:
        return visible..sort((a, b) {
          final newest = (b.firstObservedImportId ?? -1).compareTo(
            a.firstObservedImportId ?? -1,
          );
          return newest == 0 ? a.username.compareTo(b.username) : newest;
        });
    }
  }

  void _checkScrollAfterLayout() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _maybeLoadMore();
    });
  }

  void _maybeLoadMore() {
    if (_tab != 1 ||
        !_fullLists ||
        !_hasMoreRows ||
        _loadingRows ||
        _rowLoadFailed ||
        !_accountScroll.hasClients) {
      return;
    }
    final position = _accountScroll.position;
    if (position.hasContentDimensions &&
        position.extentAfter < _prefetchDistance) {
      _loadMore();
    }
  }

  void _loadMore() {
    if (!_fullLists || !_hasMoreRows || _loadingRows) return;
    setState(() {
      _loadingRows = true;
      _rowLoadFailed = false;
    });
    unawaited(_loadRows(version: _queryVersion, offset: _rows.length));
  }

  void _submitSearch() {
    if (!_fullLists) return;
    _committedSearch = _search.text.trim();
    unawaited(_reloadDashboard());
  }

  void _selectTab(int index) {
    setState(() => _tab = index);
    if (index == 1) _checkScrollAfterLayout();
  }

  void _filter(RelationshipCategory? category) {
    if (!_fullLists && category == null) return;
    if (_category == category) return;
    setState(() => _category = category);
    _reloadDashboard();
  }

  Future<void> _showAccountFilters() async {
    FocusScope.of(context).unfocus();
    final filters = await showModalBottomSheet<_AccountFilters>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) =>
          _AccountFilterSheet(initial: _filters, isSample: !_fullLists),
    );
    if (!mounted || filters == null || filters == _filters) return;
    _filters = filters;
    await _reloadDashboard();
  }

  Future<void> _copy(String username) async {
    await Clipboard.setData(ClipboardData(text: username));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.usernameCopied)));
    }
  }

  Future<void> _open(String username) async {
    // Rows come from canonical persisted identities, not an untrusted URL.
    final identity = UsernameIdentity.tryParse(username);
    if (identity == null || identity.canonical != username) return;
    try {
      final opened = await widget.openProfile(
        Uri.https('www.instagram.com', '/$username/'),
      );
      if (mounted && !opened) {
        setState(() => _notice = l.openProfileFailed);
      }
    } on Object {
      if (mounted) setState(() => _notice = l.openProfileFailed);
    }
  }

  Future<void> _openInfoLink(Uri uri) async {
    try {
      final opened = await widget.openProfile(uri);
      if (mounted && !opened) {
        setState(() => _notice = l.openInfoLinkFailed);
      }
    } on Object {
      if (mounted) setState(() => _notice = l.openInfoLinkFailed);
    }
  }

  Future<void> _openPro() async {
    final gateway = widget.purchaseGateway;
    if (gateway == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => ProScreen(gateway: gateway)),
    );
    if (mounted) await _refreshEntitlement();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final preview = _preview;
    final hasSavedAccounts = _homeCounts.values.whereType<int>().any(
      (n) => n > 0,
    );
    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ExcludeSemantics(
              child: Image(
                image: AssetImage('assets/icons/kinship_logo.png'),
                width: 28,
                height: 28,
                filterQuality: FilterQuality.high,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              l.appName,
              style: Theme.of(context).appBarTheme.titleTextStyle,
            ),
          ],
        ),
        actions: [
          if (widget.purchaseGateway != null)
            IconButton(
              key: const Key('open-pro'),
              tooltip: l.proTitle,
              onPressed: _openPro,
              icon: const Icon(Icons.auto_awesome_outlined),
            ),
          if (MediaQuery.sizeOf(context).width >= 390)
            Padding(
              padding: const EdgeInsets.only(right: 20),
              child: Center(
                child: Text(
                  l.privateByDesign,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: KinshipColors.muted,
                    letterSpacing: 1.2,
                  ),
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: _selectTab,
        destinations: [
          NavigationDestination(
            key: Key('nav-home'),
            icon: const Icon(Icons.home_outlined),
            selectedIcon: const Icon(Icons.home),
            label: l.navHome,
          ),
          NavigationDestination(
            key: Key('nav-accounts'),
            icon: const Icon(Icons.people_outline),
            selectedIcon: const Icon(Icons.people),
            label: l.navAccounts,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: CustomScrollView(
              key: ValueKey('view-$_tab'),
              controller: _tab == 1 ? _accountScroll : null,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
                  sliver: SliverList.list(
                    children: [
                      if (_tab == 0) ...[
                        Text(
                          l.homeHeadline,
                          style: hasSavedAccounts
                              ? Theme.of(context).textTheme.headlineSmall
                              : Theme.of(context).textTheme.headlineLarge,
                        ),
                        if (!hasSavedAccounts) ...[
                          const SizedBox(height: 10),
                          Text(
                            l.homeIntro,
                            style: Theme.of(context).textTheme.bodyLarge,
                          ),
                        ],
                        SizedBox(height: hasSavedAccounts ? 14 : 24),
                        _heroCard(preview, compact: hasSavedAccounts),
                      ] else ...[
                        Text(
                          l.savedAccounts,
                          style: Theme.of(context).textTheme.headlineLarge,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          l.savedAccountsIntro,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        if (!_entitlement.isPro) ...[
                          const SizedBox(height: 18),
                          Container(
                            key: const Key('sample-upgrade'),
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: KinshipColors.mint,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  l.sampleHeading,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  _entitlement.state == EntitlementState.unknown
                                      ? l.sampleUnknown
                                      : l.sampleDescription,
                                ),
                                if (widget.purchaseGateway != null) ...[
                                  const SizedBox(height: 10),
                                  TextButton.icon(
                                    key: const Key('sample-open-pro'),
                                    onPressed: _openPro,
                                    icon: const Icon(
                                      Icons.auto_awesome_outlined,
                                    ),
                                    label: Text(l.sampleUnlock),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ],
                      if (_busy || (_loadingRows && _rows.isEmpty)) ...[
                        const SizedBox(height: 12),
                        LinearProgressIndicator(semanticsLabel: l.working),
                      ],
                      if (_notice != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 14),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              _notice!,
                              key: const Key('import-notice'),
                              style: TextStyle(color: colors.onSurface),
                            ),
                          ),
                        ),
                      if (_tab == 0) ...[
                        if (preview != null) ...[
                          const SizedBox(height: 26),
                          _previewPanel(preview),
                        ],
                        SizedBox(height: hasSavedAccounts ? 22 : 32),
                        Text(
                          l.yourConnections,
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          l.savedCountsNote,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 16),
                        _statTiles(),
                        const SizedBox(height: 14),
                        OutlinedButton.icon(
                          key: const Key('explore-accounts'),
                          onPressed: () => _selectTab(1),
                          icon: const Icon(Icons.arrow_forward),
                          label: Text(l.exploreAccounts),
                        ),
                      ],
                      if (_tab == 1) ...[
                        const SizedBox(height: 24),
                        if (_fullLists)
                          TextField(
                            key: const Key('search-field'),
                            controller: _search,
                            textInputAction: TextInputAction.search,
                            decoration: InputDecoration(
                              labelText: l.searchSavedUsernames,
                              hintText: l.usernameHint,
                              prefixIcon: const Icon(Icons.search),
                              suffixIcon: IconButton(
                                tooltip: l.searchAction,
                                onPressed: _submitSearch,
                                icon: const Icon(Icons.arrow_forward),
                              ),
                              border: const OutlineInputBorder(),
                            ),
                            onSubmitted: (_) => _submitSearch(),
                          ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            if (_fullLists)
                              _categoryChip(
                                null,
                                l.filterAll,
                                _counts.isEmpty
                                    ? null
                                    : _counts.values.whereType<int>().fold<int>(
                                        0,
                                        (a, b) => a + b,
                                      ),
                              ),
                            for (final category in RelationshipCategory.values)
                              _categoryChip(
                                category,
                                _categoryLabel(category),
                                _counts[category],
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: OutlinedButton.icon(
                            key: const Key('account-filters'),
                            onPressed: _showAccountFilters,
                            icon: Icon(
                              _filters == _defaultAccountFilters
                                  ? Icons.tune
                                  : Icons.filter_alt,
                            ),
                            label: Text(l.accountFiltersAndSort),
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (!_rowLoadFailed || _rows.isNotEmpty)
                          Text(
                            _resultsCount(),
                            key: const Key('results-count'),
                          ),
                      ],
                    ],
                  ),
                ),
                if (_tab == 1 && _rows.isNotEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    sliver: SliverList.builder(
                      itemCount: _rows.length,
                      itemBuilder: (_, index) => _resultRow(_rows[index]),
                    ),
                  ),
                if (_tab == 1 &&
                    (_rowLoadFailed || (_loadingRows && _rows.isNotEmpty)))
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                    sliver: SliverToBoxAdapter(
                      child: _rowLoadFailed
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Semantics(
                                  liveRegion: true,
                                  child: Text(l.savedResultsUnavailable),
                                ),
                                OutlinedButton(
                                  key: const Key('retry-results'),
                                  onPressed: _rows.isEmpty
                                      ? _reloadDashboard
                                      : _loadMore,
                                  child: Text(l.retrySavedResults),
                                ),
                              ],
                            )
                          : LinearProgressIndicator(
                              semanticsLabel: l.loadingSavedResults,
                            ),
                    ),
                  ),
                if (_tab == 0 || (!_hasMoreRows && !_loadingRows))
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(20, 28, 20, 40),
                    sliver: SliverList.list(
                      children: [
                        _aboutResults(),
                        const SizedBox(height: 20),
                        _infoLinks(),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _resultsCount() {
    if (_loadingRows && _rows.isEmpty) return l.loadingSavedResults;
    if (_rows.isEmpty) return l.noSavedResults;
    if (_fullLists) return l.showingResults(1, _rows.length, _total);
    if (_trimmedFreeSample || _filters.sort != AccountSort.usernameAscending) {
      return l.accountSampleShowing(_rows.length);
    }
    return l.sampleShowing(_rows.length, _total);
  }

  Widget _aboutResults() => Card(
    child: ExpansionTile(
      key: const Key('about-results'),
      title: Text(l.aboutResults),
      leading: const Icon(Icons.info_outline, size: 20),
      tilePadding: const EdgeInsets.symmetric(horizontal: 16),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l.accountRelationshipDirectionExplanation),
        const SizedBox(height: 10),
        Text(l.snapshotCaveat),
        const SizedBox(height: 10),
        Text(l.privacyDisclosure, key: const Key('privacy-copy')),
      ],
    ),
  );

  Widget _infoLinks() => Container(
    key: const Key('info-footer'),
    padding: const EdgeInsets.only(top: 12),
    decoration: const BoxDecoration(
      border: Border(top: BorderSide(color: KinshipColors.line)),
    ),
    child: Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 4,
      children: [
        TextButton.icon(
          key: const Key('privacy-policy-link'),
          onPressed: () => _openInfoLink(
            Uri.https(
              'remejuan.github.io',
              '/instagram-manager-mobile/privacy/',
            ),
          ),
          icon: const Icon(Icons.privacy_tip_outlined, size: 18),
          label: Text(l.privacyPolicy),
        ),
        TextButton.icon(
          key: const Key('support-link'),
          onPressed: () => _openInfoLink(
            Uri.https(
              'remejuan.github.io',
              '/instagram-manager-mobile/support/',
            ),
          ),
          icon: const Icon(Icons.help_outline, size: 18),
          label: Text(l.support),
        ),
      ],
    ),
  );

  Widget _heroCard(ParsedImport? preview, {required bool compact}) => Container(
    key: const Key('import-hero'),
    padding: EdgeInsets.all(compact ? 16 : 22),
    decoration: BoxDecoration(
      color: KinshipColors.white,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: KinshipColors.line),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          preview == null
              ? compact
                    ? l.addAnotherExport
                    : l.startWithExport
              : l.exportReady,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        SizedBox(height: compact ? 4 : 8),
        Text(compact ? l.compactExportDescription : l.exportDescription),
        SizedBox(height: compact ? 12 : 18),
        FilledButton.icon(
          key: const Key('pick-import'),
          onPressed: _busy ? null : _pick,
          icon: const Icon(Icons.file_open_outlined),
          label: Text(preview == null ? l.chooseExport : l.chooseAnotherExport),
        ),
      ],
    ),
  );

  Widget _statTiles() => LayoutBuilder(
    builder: (context, constraints) {
      final width = (constraints.maxWidth - 12) / 2;
      final total = _homeCounts.isEmpty
          ? null
          : _homeCounts.values.whereType<int>().fold<int>(0, (a, b) => a + b);
      final stats = [
        (l.accountsStat, total, KinshipColors.sage),
        (
          l.mutual,
          _homeCounts[RelationshipCategory.mutual],
          KinshipColors.mint,
        ),
        (
          l.followingOnly,
          _homeCounts[RelationshipCategory.followingOnly],
          KinshipColors.peach,
        ),
        (
          l.followerOnly,
          _homeCounts[RelationshipCategory.followerOnly],
          KinshipColors.softMint,
        ),
        (
          l.unknown,
          _homeCounts[RelationshipCategory.unknown],
          KinshipColors.warningBg,
        ),
      ];
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final (label, count, tint) in stats)
            Semantics(
              label: l.statSemantics(label, count?.toString() ?? l.unavailable),
              child: Container(
                width: width,
                constraints: const BoxConstraints(minHeight: 112),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: tint,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      count?.toString() ?? '—',
                      style: Theme.of(context).textTheme.headlineLarge
                          ?.copyWith(fontSize: 36, height: 1.1),
                    ),
                    const SizedBox(height: 8),
                    Text(label, style: Theme.of(context).textTheme.labelLarge),
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );

  Widget _previewPanel(ParsedImport preview) {
    final invalid = preview.sides.values.fold<int>(
      0,
      (n, side) => n + side.invalidCount,
    );
    final duplicates = preview.sides.values.fold<int>(
      0,
      (n, side) => n + side.duplicateCount,
    );
    return Material(
      color: KinshipColors.white,
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: KinshipColors.line),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l.reviewBeforeSaving,
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(color: _ink, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            Text(l.partialSaferDefault),
            const SizedBox(height: 6),
            Text(l.completeCoverageExplanation),
            const SizedBox(height: 12),
            Text(
              l.recognizedSummary(
                preview.recognizedFileCount,
                invalid,
                duplicates,
              ),
            ),
            if (preview.warningCodes.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(top: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: KinshipColors.warningBg,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final warning in preview.warningCodes)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(l.warningPrefix(_warningLabel(warning))),
                      ),
                  ],
                ),
              ),
            for (final side in RelationshipSide.values)
              _sideChoice(side, preview.sides[side]),
            const SizedBox(height: 16),
            FilledButton(
              key: const Key('review-import'),
              onPressed: _busy ? null : _reviewImport,
              child: Text(l.reviewImpact),
            ),
            if (_reviewReady) ...[
              const SizedBox(height: 18),
              const Divider(),
              Text(
                l.confirmSavedChanges,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              for (final side in RelationshipSide.values)
                if (_proposals[side] case final proposal?)
                  _proposalPanel(proposal),
              if (_proposals.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(l.partialNoAbsence),
                ),
              const SizedBox(height: 10),
              FilledButton.tonal(
                key: const Key('confirm-import'),
                onPressed: _busy ? null : _confirm,
                child: Text(l.confirmSaveLocally),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sideChoice(RelationshipSide side, ParsedImportSide? data) {
    final label = side == RelationshipSide.following
        ? l.sideFollowing
        : l.sideFollowers;
    if (data == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Text(l.missingSide(label), key: Key('missing-${side.name}')),
      );
    }
    final choice = _choices[side] ?? Coverage.partial;
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l.sideObservations(label, data.observations.length, data.rowCount),
            style: const TextStyle(fontWeight: FontWeight.w700, color: _ink),
          ),
          Text(l.sideInvalidDuplicates(data.invalidCount, data.duplicateCount)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            children: [
              ChoiceChip(
                key: Key('partial-${side.name}'),
                label: Text(l.coveragePartial),
                selected: choice == Coverage.partial,
                onSelected: _busy
                    ? null
                    : (_) => _choose(side, Coverage.partial),
              ),
              ChoiceChip(
                key: Key('complete-${side.name}'),
                label: Text(l.coverageComplete),
                selected: choice == Coverage.complete,
                onSelected: _busy || data.invalidCount > 0
                    ? null
                    : (_) => _choose(side, Coverage.complete),
              ),
            ],
          ),
          if (data.invalidCount > 0) Text(l.completeUnavailable),
        ],
      ),
    );
  }

  Widget _proposalPanel(AbsenceReviewProposal proposal) {
    final label = proposal.side == RelationshipSide.following
        ? l.sideFollowingLower
        : l.sideFollowersLower;
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: KinshipColors.peach,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l.completeSideSnapshot(label),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          Text(l.previouslyPresentAbsence(proposal.presentCount, label)),
          Text(l.previouslyUnknownAbsence(proposal.unknownCount, label)),
          if (proposal.sample.isNotEmpty)
            Text(l.sampleAccounts(proposal.sample.take(10).join(', '))),
        ],
      ),
    );
  }

  Widget _categoryChip(
    RelationshipCategory? category,
    String label,
    int? count,
  ) => FilterChip(
    key: Key('category-${category?.name ?? 'all'}'),
    selected: _category == category,
    showCheckmark: false,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    padding: const EdgeInsets.symmetric(horizontal: 4),
    selectedColor: KinshipColors.peach,
    backgroundColor: KinshipColors.white,
    side: const BorderSide(color: KinshipColors.line),
    label: Text(l.filterWithCount(label, count?.toString() ?? '—')),
    onSelected: (_) => _filter(category),
  );

  Widget _resultRow(RelationshipRow row) => Card(
    key: ValueKey(row.username),
    margin: const EdgeInsets.only(top: 8),
    child: ListTile(
      title: Text(l.usernameDisplay(row.username)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _fullLists ? _rowDescription(row) : _categoryLabel(row.category),
          ),
          if (row.manualStatus != AccountManualStatus.none)
            Text(
              _statusLabel(l, row.manualStatus),
              style: Theme.of(context).textTheme.labelMedium,
            ),
        ],
      ),
      onTap: () => _copy(row.username),
      onLongPress: () => _copy(row.username),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            key: Key(
              '${_fullLists ? 'details' : 'preferences'}-${row.username}',
            ),
            tooltip: _fullLists
                ? l.detailsFor(row.username)
                : l.accountPreferences,
            icon: Icon(_fullLists ? Icons.info_outline : Icons.tune),
            onPressed: () => _details(row),
          ),
          IconButton(
            key: Key('profile-${row.username}'),
            tooltip: l.openProfileFor(row.username),
            icon: const Icon(Icons.open_in_new),
            onPressed: () => _open(row.username),
          ),
        ],
      ),
    ),
  );

  Future<void> _details(RelationshipRow row) async {
    final showEvidence = _fullLists;
    ModalRoute<dynamic>? evidenceRoute;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      backgroundColor: KinshipColors.white,
      builder: (sheetContext) {
        final evidenceAvailable = showEvidence && _fullLists;
        if (evidenceAvailable) {
          evidenceRoute = ModalRoute.of(sheetContext);
          _evidenceRoute = evidenceRoute;
        }
        return _AccountPreferencesSheet(
          row: row,
          evidence: evidenceAvailable ? _rowDescription(row) : null,
          onCopy: () => _copy(row.username),
          onOpen: () => _open(row.username),
          onSave: (ignored, keepFollowing, manualStatus, note) async {
            await widget.read.setAccountPreferences(
              row.username,
              ignored: ignored == row.ignored ? null : ignored,
              keepFollowing: keepFollowing == row.keepFollowing
                  ? null
                  : keepFollowing,
              manualStatus: manualStatus == row.manualStatus
                  ? null
                  : manualStatus,
              note: note == row.note ? null : note,
            );
            if (mounted) unawaited(_reloadDashboard());
          },
        );
      },
    );
    if (identical(_evidenceRoute, evidenceRoute)) _evidenceRoute = null;
  }

  String _rowDescription(RelationshipRow row) {
    final evidence = switch (row.category) {
      RelationshipCategory.followingOnly => l.notPresentFollowers(
        row.followersAbsenceImportId?.toString() ?? l.coverageUnknownLower,
      ),
      RelationshipCategory.followerOnly => l.notPresentFollowing(
        row.followingAbsenceImportId?.toString() ?? l.coverageUnknownLower,
      ),
      _ => _categoryLabel(row.category),
    };
    String latest(String label, Coverage coverage, int? importId) =>
        importId == null
        ? l.coverageWithoutImport(label, _coverageLabel(coverage))
        : l.coverageWithImport(label, _coverageLabel(coverage), importId);
    return l.rowEvidence(
      evidence,
      latest(
        l.sideFollowingLower,
        row.followingCoverage,
        row.followingCoverageImportId,
      ),
      latest(
        l.sideFollowersLower,
        row.followersCoverage,
        row.followersCoverageImportId,
      ),
    );
  }

  String _coverageLabel(Coverage coverage) => switch (coverage) {
    Coverage.partial => l.coveragePartialLower,
    Coverage.complete => l.coverageCompleteLower,
    Coverage.missing => l.coverageMissingLower,
  };

  String _categoryLabel(RelationshipCategory category) => switch (category) {
    RelationshipCategory.mutual => l.mutual,
    RelationshipCategory.followingOnly => l.followingOnly,
    RelationshipCategory.followerOnly => l.followerOnly,
    RelationshipCategory.unknown => l.unknown,
  };

  String _warningLabel(ImportWarningCode code) => switch (code) {
    ImportWarningCode.invalidRows => l.warningInvalidRows,
    ImportWarningCode.duplicateRows => l.warningDuplicateRows,
    ImportWarningCode.conflictingDuplicate => l.warningConflictingDuplicate,
  };
}

class _AccountFilterSheet extends StatefulWidget {
  const _AccountFilterSheet({required this.initial, required this.isSample});

  final _AccountFilters initial;
  final bool isSample;

  @override
  State<_AccountFilterSheet> createState() => _AccountFilterSheetState();
}

class _AccountFilterSheetState extends State<_AccountFilterSheet> {
  late bool _includeIgnored = widget.initial.includeIgnored;
  late bool _includeKeepFollowing = widget.initial.includeKeepFollowing;
  late bool _includeDeleted = widget.initial.includeDeleted;
  late AccountManualStatus? _status = widget.initial.manualStatus;
  late AccountSort _sort = widget.initial.sort;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final selectingDeleted = _status == AccountManualStatus.deleted;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l.accountFiltersAndSort,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            if (widget.isSample) ...[
              const SizedBox(height: 8),
              Text(l.sampleDescription),
            ],
            const SizedBox(height: 16),
            DropdownButtonFormField<AccountSort>(
              key: const Key('account-filter-sort'),
              initialValue: _sort,
              isExpanded: true,
              decoration: InputDecoration(labelText: l.accountSort),
              items: [
                DropdownMenuItem(
                  value: AccountSort.usernameAscending,
                  child: Text(l.accountSortUsernameAscending),
                ),
                DropdownMenuItem(
                  value: AccountSort.usernameDescending,
                  child: Text(l.accountSortUsernameDescending),
                ),
                DropdownMenuItem(
                  value: AccountSort.recentlyObserved,
                  child: Text(l.accountSortRecentlyObserved),
                ),
              ],
              onChanged: (value) {
                if (value != null) setState(() => _sort = value);
              },
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<AccountManualStatus>(
              key: const Key('account-filter-status'),
              // `none` is the menu's "all" option, not a row-level filter.
              initialValue: _status ?? AccountManualStatus.none,
              isExpanded: true,
              decoration: InputDecoration(labelText: l.accountManualStatus),
              items: [
                for (final value in AccountManualStatus.values)
                  DropdownMenuItem(
                    value: value,
                    child: Text(
                      _statusLabel(
                        l,
                        value == AccountManualStatus.none ? null : value,
                      ),
                    ),
                  ),
              ],
              onChanged: (value) => setState(() {
                _status = value == AccountManualStatus.none ? null : value;
              }),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('account-filter-ignored'),
              contentPadding: EdgeInsets.zero,
              title: Text(l.accountIncludeIgnored),
              value: _includeIgnored,
              onChanged: (value) => setState(() => _includeIgnored = value),
            ),
            SwitchListTile(
              key: const Key('account-filter-keep-following'),
              contentPadding: EdgeInsets.zero,
              title: Text(l.accountIncludeKeepFollowing),
              value: _includeKeepFollowing,
              onChanged: (value) =>
                  setState(() => _includeKeepFollowing = value),
            ),
            SwitchListTile(
              key: const Key('account-filter-deleted'),
              contentPadding: EdgeInsets.zero,
              title: Text(l.accountIncludeDeleted),
              value: _includeDeleted || selectingDeleted,
              onChanged: selectingDeleted
                  ? null
                  : (value) => setState(() => _includeDeleted = value),
            ),
            const SizedBox(height: 12),
            FilledButton(
              key: const Key('apply-account-filters'),
              onPressed: () => Navigator.of(context).pop<_AccountFilters>((
                includeIgnored: _includeIgnored,
                includeKeepFollowing: _includeKeepFollowing,
                includeDeleted: _includeDeleted,
                manualStatus: _status,
                sort: _sort,
              )),
              child: Text(l.accountApplyFilters),
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountPreferencesSheet extends StatefulWidget {
  const _AccountPreferencesSheet({
    required this.row,
    required this.evidence,
    required this.onCopy,
    required this.onOpen,
    required this.onSave,
  });

  final RelationshipRow row;
  final String? evidence;
  final VoidCallback onCopy;
  final VoidCallback onOpen;
  final Future<void> Function(bool, bool, AccountManualStatus, String) onSave;

  @override
  State<_AccountPreferencesSheet> createState() =>
      _AccountPreferencesSheetState();
}

class _AccountPreferencesSheetState extends State<_AccountPreferencesSheet> {
  late final _note = TextEditingController(text: widget.row.note);
  late bool _ignored = widget.row.ignored;
  late bool _keepFollowing = widget.row.keepFollowing;
  late AccountManualStatus _status = widget.row.manualStatus;
  bool _saving = false;
  bool _failed = false;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _failed = false;
    });
    try {
      await widget.onSave(_ignored, _keepFollowing, _status, _note.text);
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    } on Object {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final row = widget.row;
    final evidence = widget.evidence;
    final text = Theme.of(context).textTheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          24,
          0,
          24,
          24 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.usernameDisplay(row.username), style: text.titleLarge),
            if (evidence != null) ...[
              const SizedBox(height: 8),
              Text(evidence),
              const SizedBox(height: 12),
              if (row.firstObservedImportId case final id?)
                Text(l.accountFirstObserved(id)),
              if (row.lastObservedImportId case final id?)
                Text(l.accountLastObserved(id)),
              Text(l.snapshotEvidenceNote, style: text.bodySmall),
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  OutlinedButton.icon(
                    onPressed: widget.onCopy,
                    icon: const Icon(Icons.copy_outlined),
                    label: Text(l.copyUsername),
                  ),
                  OutlinedButton.icon(
                    onPressed: widget.onOpen,
                    icon: const Icon(Icons.open_in_new),
                    label: Text(l.openProfile),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Divider(),
            ],
            const SizedBox(height: 8),
            Text(l.accountPreferences, style: text.titleMedium),
            const SizedBox(height: 4),
            Text(l.accountPreferenceExplanation, style: text.bodySmall),
            SwitchListTile(
              key: const Key('preference-ignored'),
              contentPadding: EdgeInsets.zero,
              title: Text(l.accountIgnore),
              value: _ignored,
              onChanged: _saving
                  ? null
                  : (value) => setState(() => _ignored = value),
            ),
            SwitchListTile(
              key: const Key('preference-keep-following'),
              contentPadding: EdgeInsets.zero,
              title: Text(l.accountKeepFollowing),
              value: _keepFollowing,
              onChanged: _saving
                  ? null
                  : (value) => setState(() => _keepFollowing = value),
            ),
            DropdownButtonFormField<AccountManualStatus>(
              key: const Key('preference-status'),
              initialValue: _status,
              isExpanded: true,
              decoration: InputDecoration(labelText: l.accountManualStatus),
              items: [
                for (final value in AccountManualStatus.values)
                  DropdownMenuItem(
                    value: value,
                    child: Text(_statusLabel(l, value)),
                  ),
              ],
              onChanged: _saving
                  ? null
                  : (value) {
                      if (value != null) setState(() => _status = value);
                    },
            ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('preference-note'),
              controller: _note,
              enabled: !_saving,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: l.accountPrivateNote,
                border: const OutlineInputBorder(),
              ),
            ),
            if (_failed) ...[
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: Text(l.accountPreferenceSaveFailed),
              ),
            ],
            const SizedBox(height: 16),
            if (_saving) LinearProgressIndicator(semanticsLabel: l.working),
            FilledButton(
              key: const Key('save-account-preferences'),
              onPressed: _saving ? null : _save,
              child: Text(l.accountSavePreferences),
            ),
          ],
        ),
      ),
    );
  }
}
