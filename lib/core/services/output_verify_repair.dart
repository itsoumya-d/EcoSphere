import 'dart:convert';
import 'dart:io';
import '../../features/dashboard/domain/emission_factors.dart';

/// Single weighted rubric check loaded from `rubric.json`.
class RubricCheck {
  final String id;
  final int weight;
  final bool mechanical;
  final String description;

  const RubricCheck({required this.id, required this.weight, required this.mechanical, required this.description});

  factory RubricCheck.fromJson(Map<String, dynamic> j) {
    final id = j['id']?.toString().trim() ?? '';
    final w = j['weight'];
    final mech = j['mechanical'];
    if (id.isEmpty || w is! int || w <= 0 || mech is! bool) throw const FormatException('Invalid rubric check');
    return RubricCheck(id: id, weight: w, mechanical: mech, description: j['description']?.toString() ?? '');
  }
}

/// Top-level rubric configuration loaded from `rubric.json`.
class RubricConfig {
  final int threshold;
  final int maxRounds;
  final double maxQuantity;
  final List<RubricCheck> checks;

  const RubricConfig({required this.threshold, required this.maxRounds, required this.maxQuantity, required this.checks});

  factory RubricConfig.fromJson(Map<String, dynamic> j) {
    final t = j['threshold'];
    final r = j['max_rounds'];
    final q = j['max_quantity'];
    final c = j['checks'];
    if (t is! int || t < 0 || t > 100 || r is! int || r < 1 || q is! num || q <= 0 || c is! List || c.isEmpty) {
      throw const FormatException('Invalid rubric configuration');
    }
    return RubricConfig(
      threshold: t,
      maxRounds: r,
      maxQuantity: q.toDouble(),
      checks: c.map((x) => RubricCheck.fromJson(Map<String, dynamic>.from(x as Map))).toList(),
    );
  }

  static RubricConfig load([String path = 'rubric.json']) {
    final file = File(path);
    if (!file.existsSync()) throw FileSystemException('Rubric file not found', path);
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map<String, dynamic>) throw const FormatException('Rubric root must be a JSON object');
    return RubricConfig.fromJson(decoded);
  }
}

/// Result of scoring an EcoSphere activity payload against [RubricConfig].
class VerificationReport {
  final int score;
  final bool passed;
  final List<String> mechanicalIssues;
  final List<String> humanReports;
  final Map<String, bool> checkPassed;

  const VerificationReport({
    required this.score,
    required this.passed,
    required this.mechanicalIssues,
    required this.humanReports,
    required this.checkPassed,
  });
}

/// Outcome of running the bounded verify-and-repair loop with a JSONL ledger.
class RepairLoopResult {
  final int roundsRun;
  final int initialScore;
  final int finalScore;
  final bool passed;
  final List<String> humanReports;
  final Map<String, dynamic> output;

  const RepairLoopResult({
    required this.roundsRun,
    required this.initialScore,
    required this.finalScore,
    required this.passed,
    required this.humanReports,
    required this.output,
  });
}

double? _lookupFactor(String type, String category) => switch (type) {
  'transport' => EmissionFactors.transportation[category],
  'diet' => EmissionFactors.diet[category],
  'energy' => EmissionFactors.energy[category],
  'waste' => EmissionFactors.waste[category],
  'shopping' => EmissionFactors.shopping[category],
  _ => null,
};

/// Scores an EcoSphere activity output payload from 0 to 100 against [rubric].
VerificationReport verifyOutput(Map<String, dynamic> payload, RubricConfig rubric) {
  final rawType = payload['type']?.toString() ?? '';
  final rawCat = payload['category']?.toString() ?? '';
  final rawUser = payload['user_id']?.toString() ?? '';
  final t = rawType.trim().toLowerCase();
  final c = rawCat.trim().toLowerCase();
  final u = rawUser.trim();
  final factor = _lookupFactor(t, c);
  final qty = payload['quantity'];
  final impact = payload['carbon_impact'];
  final eco = payload['eco_score'];
  final id = payload['id']?.toString().trim() ?? '';
  final mech = <String>[];
  final human = <String>[];
  final map = <String, bool>{};
  int score = 0;

  for (final chk in rubric.checks) {
    bool ok = false;
    switch (chk.id) {
      case 'format_normalized':
        ok = rawType.isNotEmpty && rawType == t && rawCat.isNotEmpty && rawCat == c && rawUser == u;
        if (!ok) mech.add('format_normalized: trim/lowercase type, category, user_id');
      case 'required_ids_present':
        if (u.isEmpty) { human.add('human_review: missing user_id cannot be inferred'); }
        else if (id.isEmpty) { mech.add('required_ids_present: missing id'); }
        else { ok = true; }
      case 'known_category':
        ok = factor != null;
        if (!ok) human.add('human_review: unknown type/category "$t:$c"');
      case 'quantity_in_range':
        if (qty is! num || !qty.isFinite || qty < 0) { human.add('human_review: invalid quantity ($qty)'); }
        else if (qty == 0 || qty > rubric.maxQuantity) { mech.add('quantity_in_range: clamp to (0, ${rubric.maxQuantity}]'); }
        else { ok = true; }
      case 'carbon_impact_present':
        if (factor == null || qty is! num || !qty.isFinite || qty < 0) { human.add('human_review: cannot compute carbon_impact'); }
        else if (impact is! num || !impact.isFinite || (impact.toDouble() - factor * qty.toDouble()).abs() > 1e-3) { mech.add('carbon_impact_present'); }
        else { ok = true; }
      case 'eco_score_in_range':
        ok = eco is num && eco.isFinite && eco >= 0.0 && eco <= 1000.0;
        if (!ok) mech.add('eco_score_in_range');
    }
    map[chk.id] = ok;
    if (ok) score += chk.weight;
  }
  final clamped = score.clamp(0, 100);
  return VerificationReport(score: clamped, passed: clamped >= rubric.threshold && human.isEmpty, mechanicalIssues: mech, humanReports: human, checkPassed: map);
}

/// Repairs only mechanical defects across at most 3 rounds and appends one JSONL line per round.
RepairLoopResult repairOutputLoop(Map<String, dynamic> payload, RubricConfig rubric, {required String ledgerPath, int maxRounds = 3}) {
  final cap = maxRounds.clamp(1, 3);
  final cur = Map<String, dynamic>.from(payload);
  final init = verifyOutput(cur, rubric);
  var latest = init;
  int rounds = 0;

  while (rounds < cap && !latest.passed && latest.mechanicalIssues.isNotEmpty) {
    final before = latest.score;
    final fixed = <String>[];
    if (cur['type'] is String) cur['type'] = (cur['type'] as String).trim().toLowerCase();
    if (cur['category'] is String) cur['category'] = (cur['category'] as String).trim().toLowerCase();
    if (cur['user_id'] is String) cur['user_id'] = (cur['user_id'] as String).trim();
    if (latest.checkPassed['format_normalized'] == false) fixed.add('format_normalized');

    final uid = cur['user_id']?.toString() ?? '';
    final type = cur['type']?.toString() ?? '';
    final cat = cur['category']?.toString() ?? '';
    if (uid.isNotEmpty && (cur['id']?.toString().trim().isEmpty ?? true)) {
      cur['id'] = '${uid}_${type}_deterministic';
      fixed.add('required_ids_present');
    }
    final qty = cur['quantity'];
    if (qty is num && qty.isFinite && qty >= 0 && (qty == 0 || qty > rubric.maxQuantity)) {
      cur['quantity'] = qty == 0 ? 1.0 : rubric.maxQuantity;
      fixed.add('quantity_in_range');
    }
    final factor = _lookupFactor(type, cat);
    final vq = cur['quantity'];
    if (factor != null && vq is num && vq.isFinite && vq > 0 && latest.checkPassed['carbon_impact_present'] == false) {
      cur['carbon_impact'] = double.parse((factor * vq.toDouble()).toStringAsFixed(4));
      fixed.add('carbon_impact_present');
    }
    final eco = cur['eco_score'];
    if (eco is num && eco.isFinite && (eco < 0.0 || eco > 1000.0)) {
      cur['eco_score'] = eco.toDouble().clamp(0.0, 1000.0);
      fixed.add('eco_score_in_range');
    } else if (eco is! num && cur['carbon_impact'] is num) {
      cur['eco_score'] = double.parse(CarbonCalculator.toEcoScore((cur['carbon_impact'] as num).toDouble().abs()).toStringAsFixed(2));
      fixed.add('eco_score_in_range');
    }

    rounds += 1;
    latest = verifyOutput(cur, rubric);
    final line = jsonEncode({
      'round': rounds,
      'score_before': before,
      'score_after': latest.score,
      'passed': latest.passed,
      'fixed_checks': fixed,
      'human_reports': latest.humanReports,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
    File(ledgerPath).writeAsStringSync('$line\n', mode: FileMode.append);
    if (fixed.isEmpty) break;
  }

  return RepairLoopResult(roundsRun: rounds, initialScore: init.score, finalScore: latest.score, passed: latest.passed, humanReports: latest.humanReports, output: cur);
}
