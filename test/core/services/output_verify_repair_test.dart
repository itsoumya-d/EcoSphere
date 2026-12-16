import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:ecosphare/core/services/output_verify_repair.dart';

void main() {
  late RubricConfig rubric;
  late Directory tempDir;

  setUp(() {
    rubric = RubricConfig.load('rubric.json');
    tempDir = Directory.systemTemp.createTempSync('ecosphere_vr_');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('Output verify-and-repair loop', () {
    test('test_valid_output_scores_100: valid EPA car_gasoline activity scores 100 and passes', () {
      final report = verifyOutput({
        'id': 'u1_transport_1', 'user_id': 'u1', 'type': 'transport',
        'category': 'car_gasoline', 'quantity': 10.0, 'carbon_impact': 4.04, 'eco_score': 1000.0,
      }, rubric);
      expect(report.score, equals(100));
      expect(report.passed, isTrue);
      expect(report.humanReports, isEmpty);
    });

    test('test_mechanical_broken_fixture_repairs_to_pass: fixes format, missing fields, and eco_score bounds with ledger', () {
      final ledger = '${tempDir.path}/ledger.jsonl';
      final sw = Stopwatch()..start();
      final res = repairOutputLoop({
        'user_id': ' u42 ', 'type': ' Transport ', 'category': ' Car_Gasoline ', 'quantity': 10.0, 'eco_score': 1500.0,
      }, rubric, ledgerPath: ledger);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(16));
      expect(res.initialScore, equals(40));
      expect(res.initialScore, lessThan(rubric.threshold));
      expect(res.finalScore, equals(100));
      expect(res.passed, isTrue);
      expect(res.roundsRun, inInclusiveRange(1, 3));
      expect(res.output['carbon_impact'], equals(4.04));
      expect(res.output['eco_score'], equals(1000.0));
      final lines = File(ledger).readAsLinesSync();
      expect(lines.length, equals(res.roundsRun));
      expect((jsonDecode(lines.first) as Map<String, dynamic>)['score_after'], equals(100));
    });

    test('test_non_mechanical_fault_reported_not_guessed: unknown category and negative quantity stay unmutated', () {
      final ledger = '${tempDir.path}/ledger.jsonl';
      final res = repairOutputLoop({
        'id': 'u9_1', 'user_id': 'u9', 'type': 'transport', 'category': 'quantum_jetpack', 'quantity': -5.0,
      }, rubric, ledgerPath: ledger);
      expect(res.passed, isFalse);
      expect(res.output['category'], equals('quantum_jetpack'));
      expect(res.output['quantity'], equals(-5.0));
      expect(res.humanReports.any((r) => r.contains('quantum_jetpack')), isTrue);
    });

    test('test_empty_payload_and_missing_rubric_errors: empty payload fails safely and missing rubric throws', () {
      final report = verifyOutput({}, rubric);
      expect(report.passed, isFalse);
      expect(report.score, equals(0));
      expect(report.humanReports, isNotEmpty);
      expect(() => RubricConfig.load('${tempDir.path}/missing.json'), throwsA(isA<FileSystemException>()));
      expect(() => RubricConfig.fromJson({'threshold': 200}), throwsFormatException);
    });

    test('test_rounds_capped_at_three: maxRounds > 3 is clamped and stops at <= 3 JSONL entries', () {
      final ledger = '${tempDir.path}/ledger.jsonl';
      final res = repairOutputLoop({
        'user_id': 'u7', 'type': 'TRANSPORT', 'category': 'car_gasoline', 'quantity': 10.0,
      }, rubric, ledgerPath: ledger, maxRounds: 10);
      expect(res.roundsRun, inInclusiveRange(1, 3));
      expect(res.passed, isTrue);
      expect(File(ledger).readAsLinesSync().length, lessThanOrEqualTo(3));
    });

    test('test_score_bounds_and_ledger_invariant: scores stay 0..100 and every ledger line parses cleanly', () {
      final ledger = '${tempDir.path}/ledger.jsonl';
      final res = repairOutputLoop({'user_id': ' u5 ', 'type': 'Diet', 'category': 'unknown', 'quantity': 12000.0}, rubric, ledgerPath: ledger);
      expect(res.initialScore, inInclusiveRange(0, 100));
      expect(res.finalScore, inInclusiveRange(0, 100));
      expect(res.output['quantity'], equals(rubric.maxQuantity));
      for (final line in File(ledger).readAsLinesSync()) {
        expect((jsonDecode(line) as Map<String, dynamic>)['score_after'], inInclusiveRange(0, 100));
      }
    });
  });
}
