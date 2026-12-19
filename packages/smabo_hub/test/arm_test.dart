import 'dart:async';
import 'dart:math' as math;

import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';
import 'motion_test.dart' show robot, data;

final arm = ArmShape.smabo;
Map<String, Joint> joints([double limit = math.pi / 2]) =>
    {for (final n in arm.joints) n: Joint(n, min: -limit, max: limit)};
Map<String, double> at(double a, double b, double c) => {'arm_joint_1': a, 'arm_joint_2': b, 'arm_joint_3': c};
double far(Vec a, Vec b) =>
    math.sqrt(math.pow(a.$1 - b.$1, 2) + math.pow(a.$2 - b.$2, 2) + math.pow(a.$3 - b.$3, 2));

Map<String, dynamic> armConfig({bool gripper = true, bool extra = false}) => {
      'modes': {'servos': true, 'encoder_drive': true},
      'dc': {'wheel_separation': 0.13, 'max_linear': 0.3, 'max_angular': 1.5},
      'servos': {
        'joints': {
          for (var i = 1; i <= (extra ? 5 : 4); i++)
            'arm_joint_$i': {'min_angle': -90, 'max_angle': 90, 'init_angle': i == 2 ? 40 : (i == 3 ? 50 : 0), 'enabled': i != 4 || gripper},
        }
      },
    };

void main() {
  group('the shape', () {
    final s = ArmSolver(arm, joints());

    test('where the tip is, by hand', () {
      expect(far(s.tip(at(0, 0, 0)), (0.0225, 0.0012, 0.26045)), lessThan(1e-9)); // straight up
      // the first joint turns it to the left, the second tips it to the front
      expect(far(s.tip(at(math.pi / 2, 0, 0)), (0.010 - 0.0012, 0.0125, 0.26045)), lessThan(1e-9));
      expect(far(s.tip(at(0, math.pi / 2, 0)), (0.010 + 0.0515 + 0.06745, 0.0012, 0.1415 - 0.0125)), lessThan(1e-9));
    });

    test('there and back: every place the arm can reach is found, close to where it is', () {
      final rnd = math.Random(3);
      for (var i = 0; i < 60; i++) {
        double q() => (rnd.nextDouble() - 0.5) * 2.4;
        final from = at(q(), q(), q()), to = s.tip(at(q(), q(), q()));
        final plan = ArmSolver(ArmShape('a', arm.steps), joints()).plan(from, to);
        expect(plan.nearest, isNull, reason: '$from → $to');
        expect(far(s.tip(plan.path.last), to), lessThan(0.0011));
        for (final p in plan.path) {
          expect(p.values.every((v) => v.abs() <= math.pi / 2 + 1e-9), isTrue);
        }
      }
    });

    test('a straight line stays one', () {
      final from = at(0, 0.7, 0.9), a = s.tip(from);
      final plan = s.plan(from, (a.$1 - 0.02, a.$2 + 0.02, a.$3 + 0.02));
      expect(plan.straight, isTrue);
      for (final q in plan.path) {
        final p = s.tip(q), k = (p.$3 - a.$3) / 0.02;
        expect(far(p, (a.$1 - 0.02 * k, a.$2 + 0.02 * k, a.$3 + 0.02 * k)), lessThan(0.003));
      }
    });

    test('too far: the nearest place is told; into the body: no', () {
      final a = s.tip(at(0, 0, 0));
      final plan = s.plan(at(0, 0, 0), (a.$1, a.$2, a.$3 + 0.05));
      expect(plan.path, isEmpty);
      expect(plan.nearest!.$3, closeTo(0.2616, 0.002));
      expect(s.plan(at(0, 1.2, 1.2), (0.0665, 0.0012, 0.08)).hitsBody, isTrue);
    });

    test('another arm: slides and fixed turns; JSON there and back; broken ones are left out', () {
      final other = ArmShape('lift', [
        ArmStep((0, 0, 0.1), joint: 'up'),
        ArmStep((0, 0, 0.1), rpy: (0, math.pi / 2, 0), joint: 'out'),
      ]);
      final j = {
        'up': const Joint('up', revolute: false, min: 0, max: 0.5),
        'out': const Joint('out', revolute: false, min: 0, max: 0.5),
      };
      for (final a in [other, ArmShape.parse(other.toJson())!]) {
        final s = ArmSolver(a, j);
        expect(far(s.tip({'up': 0.2, 'out': 0.3}), (0.3, 0, 0.4)), lessThan(1e-9));
        final plan = s.plan({'up': 0.2, 'out': 0.3}, (0.35, 0, 0.3));
        expect(plan.path.last['up'], closeTo(0.1, 1e-3));
        expect(plan.path.last['out'], closeTo(0.35, 1e-3));
        expect(s.plan({'up': 0.2, 'out': 0.3}, (0.3, 0.1, 0.4)).nearest, isNotNull); // cannot go sideways
      }
      expect(ArmShape.parse(arm.toJson())!.toJson(), arm.toJson());
      final ok = arm.toJson();
      for (final bad in [
        null,
        {...ok, 'steps': 'x'},
        {...ok, 'steps': [{'xyz': [0, 0]}]},
        {...ok, 'steps': [{'xyz': [0, 0, 1]}]}, // nothing moves
        {...ok, 'steps': [{'xyz': [0, 0, 1], 'joint': 'a', 'axis': [0, 0, 0]}]},
        {...ok, 'keep_out': [{'min': [0, 0, 0]}]},
      ]) {
        expect(ArmShape.parse(bad), isNull);
      }
    });
  });

  test('the list of joints: smabo\'s arm is known by its joints, another is not; merged with its device', () {
    expect(JointList.fromEsp32(armConfig()).arms.single.name, 'arm');
    expect(JointList.fromEsp32(armConfig(extra: true)).arms, isEmpty);
    final own = JointList.parse({
      'joints': [{'name': 'a', 'min': -1, 'max': 1}],
      'arms': [
        {'name': 'x', 'steps': [{'xyz': [0, 0, 1], 'joint': 'a'}]},
        {'name': 'y', 'steps': [{'xyz': [0, 0, 1], 'joint': 'not there'}]},
      ],
    })!;
    expect([for (final a in JointList.merge([own, JointList.fromEsp32(armConfig())]).arms) a.name], ['x', 'arm']);
    expect(JointList.parse({'joints': []})!.toJson().containsKey('arms'), isFalse);
  });

  group('the tools', () {
    late Hub hub;
    setUp(() async {
      hub = await startHub();
      expect(await hub.llm.changePermissions({'allow_motion': true}), isNull);
    });
    tearDown(() => hub.stop());
    Future<ToolResult> call(String name, Map<String, dynamic> args) => hub.llm.tools.call(name, args, caller: 'test');
    Future<List<String>> names() async => [for (final t in await hub.llm.tools.list()) t.name];

    test('move_arm: slow, all joints together, and it says where the tip is', () async {
      final r = await robot(hub, cfg: armConfig());
      expect(await names(), containsAll([MotionTools.moveArm, MotionTools.setGripper]));
      final t = Stopwatch()..start();
      final res = await call(MotionTools.moveArm, {'up_m': 0.03, 'left_m': 0.01});
      expect(res.ok, isTrue, reason: res.text);
      expect(t.elapsedMilliseconds, greaterThan(280)); // 10 cm/s at most
      expect(res.text, allOf(contains('0.010 m left'), contains('0.030 m up'), contains('as told')));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(r.servo.first['joint_names'], arm.joints);
      var was = [0.0, 40 * math.pi / 180, 50 * math.pi / 180];
      for (final m in r.servo) {
        final now = ((m['points'] as List).first['positions'] as List).cast<num>().map((v) => v.toDouble()).toList();
        for (var i = 0; i < 3; i++) {
          expect((now[i] - was[i]).abs(), lessThan(0.053)); // 60 deg/s, every 50 ms
        }
        was = now;
      }
      // the next one starts from there
      final back = await call(MotionTools.moveArm, {'up_m': -0.03, 'left_m': -0.01});
      expect(back.text, contains('-0.030 m up'));
      await r.close();
    });

    test('out of reach, nothing to do, limits: refused before anything moves', () async {
      final r = await robot(hub, cfg: armConfig());
      final far = await call(MotionTools.moveArm, {'forward_m': 0.2});
      expect((far.status, far.reason), ('rejected', ToolReason.armOutOfReach));
      expect(far.text, contains('nearest'));
      expect((await call(MotionTools.moveArm, {})).reason, contains('how far'));
      expect((await call(MotionTools.moveArm, {'up_m': 3})).reason, contains(ToolReason.invalidArgs));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(r.servo, isEmpty);
      await r.close();
    });

    test('set_gripper; get_status; a gripper without power is not offered', () async {
      final r = await robot(hub, cfg: armConfig());
      final res = await call(MotionTools.setGripper, {'open_percent': 80});
      expect(res.text, contains('80% open'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(((r.servo.last['points'] as List).first['positions'] as List).single, closeTo(math.pi * 0.3, 1e-6));
      expect((await call(BuiltinTools.getStatus, {})).text, contains('"gripper_open_percent":80'));
      r.c.send(pub('/esp32/config', {'data': '{"modes":{"servos":true},"servos":{"joints":{"arm_joint_1":{}}}}'}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await names(), isNot(contains(MotionTools.moveArm)));
      expect((await call(MotionTools.moveArm, {'up_m': 0.01})).reason, ToolReason.noArm);
      await r.close();
    });

    test('stop ends it on the way', () async {
      final r = await robot(hub, cfg: armConfig());
      final going = call(MotionTools.moveArm, {'up_m': 0.06, 'forward_m': -0.05});
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await call(BuiltinTools.stop, {});
      final res = await going;
      expect((res.status, res.reason), ('aborted', ToolReason.stopped));
      expect(res.text, contains('the tip moved'));
      final n = r.servo.length;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(r.servo.length, lessThanOrEqualTo(n + 1));
      await r.close();
    });

    test('photo: after the move, only with the permission for the camera', () async {
      final r = await robot(hub, cfg: armConfig());
      final a = await app(hub);
      var asked = 0;
      final answering = Timer.periodic(const Duration(milliseconds: 20), (_) {
        for (final f in a.inbox.where((f) => f['topic'] == '/camera/snapshot')) {
          asked++;
          a.send(pub('/app/camera/snapshot/result',
              {'data': '{"id":"${data(f)['id']}","status":"succeeded","mime":"image/jpeg","data":"AAAA"}'}));
        }
        a.inbox.clear();
      });
      final no = await call(MotionTools.setGripper, {'open_percent': 10, 'photo': true});
      expect(no.ok, isTrue);
      expect((no.image, asked), (null, 0));
      expect(no.text, contains(ToolReason.cameraNotAllowed));
      await hub.llm.changePermissions({'allow_camera': true});
      final yes = await call(MotionTools.setGripper, {'open_percent': 20, 'photo': true});
      expect(yes.image!.data, 'AAAA');
      expect(yes.text, contains('20% open'));
      expect((await call(MotionTools.setGripper, {'open_percent': 30})).image, isNull);
      answering.cancel();
      await a.close();
      await r.close();
    });
  });
}
