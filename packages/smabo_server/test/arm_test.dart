import 'dart:async';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'mcu_info.dart';
import 'helpers.dart';
import 'motion_test.dart' show robot, data, until;

final arm = smaboArm;
Map<String, Joint> joints([double limit = math.pi / 2]) =>
    {for (final n in arm.joints) n: Joint(n, min: -limit, max: limit)};
Map<String, double> at(double a, double b, double c) => {'arm_joint_1': a, 'arm_joint_2': b, 'arm_joint_3': c};
double far(Vec a, Vec b) =>
    math.sqrt(math.pow(a.$1 - b.$1, 2) + math.pow(a.$2 - b.$2, 2) + math.pow(a.$3 - b.$3, 2));

double deg(Vec a, Vec b) {
  double len(Vec v) => math.sqrt(v.$1 * v.$1 + v.$2 * v.$2 + v.$3 * v.$3);
  return math.acos(((a.$1 * b.$1 + a.$2 * b.$2 + a.$3 * b.$3) / len(a) / len(b)).clamp(-1.0, 1.0)) * 180 / math.pi;
}

/// A 6-axis arm like many: waist, shoulder, elbow, then a wrist that turns,
/// bends and turns. [n] leaves out the last joints (5: no last turn).
ArmShape sixAxis([int n = 6]) {
  final steps = [
    ArmStep((0, 0, 0.1), joint: 'j1'),
    ArmStep((0, 0, 0.05), joint: 'j2', axis: (0, 1, 0)),
    ArmStep((0, 0, 0.2), joint: 'j3', axis: (0, 1, 0)),
    ArmStep((0, 0, 0.15), joint: 'j4'),
    ArmStep((0, 0, 0.05), joint: 'j5', axis: (0, 1, 0)),
    ArmStep((0, 0, 0.03), joint: 'j6'),
  ];
  return ArmShape('six', [...steps.take(n), ArmStep((0, 0, 0.06))]);
}

Map<String, Joint> sixJoints(ArmShape a) => {for (final n in a.joints) n: Joint(n, min: -math.pi, max: math.pi)};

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
        {...ok, 'keep_out': [{'min': [0, 0, 0]}]},
      ]) {
        expect(ArmShape.parse(bad), isNull);
      }
    });
  });

  group('which way the tip points', () {
    test('by joints: 3 cannot choose, 4 and 5 point, 6 also twist; smabo\'s arm points along its last step', () {
      expect([for (final n in [3, 4, 5, 6, 7]) (ArmSolver.canPoint(n), ArmSolver.canTwist(n))],
          [(false, false), (true, false), (true, false), (true, true), (true, true)]);
      final s = ArmSolver(arm, joints());
      expect(s.joints, 3);
      final up = s.pose(at(0, 0, 0));
      expect(deg(up.point, (0.0125, 0.0012, 0.06745)), lessThan(0.01)); // the last step's way
      expect(deg(s.pose(at(0, math.pi / 2, 0)).point, (1, 0, 0)), lessThan(12)); // tipped to the front
    });

    test('6 axes: there, pointing down or forward; twisted by an angle', () {
      final a = sixAxis(), s = ArmSolver(a, sixJoints(a));
      final from = {'j1': 0.0, 'j2': 0.3, 'j3': 0.8, 'j4': 0.0, 'j5': 0.6, 'j6': 0.0};
      for (final (way, target) in [('down', (0.3, 0.05, 0.15)), ('forward', (0.32, -0.04, 0.3))]) {
        final plan = s.planPose(from, target, point: pointings[way]);
        expect(plan.path, isNotEmpty, reason: way);
        final end = s.pose(plan.path.last);
        expect(far(end.at, target), lessThan(0.0011), reason: way);
        expect(deg(end.point, pointings[way]!), lessThan(ArmSolver.pointNear), reason: way);
      }
      final was = s.pose(from);
      final plan = s.planPose(from, was.at, twist: math.pi / 6);
      final end = s.pose(plan.path.last);
      expect(far(end.at, was.at), lessThan(0.0011));
      expect(deg(end.point, was.point), lessThan(ArmSolver.pointNear));
      expect(deg(end.side, was.side), closeTo(30, ArmSolver.pointNear));
      // the way it was pointing, kept on a move
      final keep = s.planPose(from, (was.at.$1 - 0.03, was.at.$2, was.at.$3), point: was.point);
      expect(deg(s.pose(keep.path.last).point, was.point), lessThan(ArmSolver.pointNear));
    });

    test('5 axes points down; 4 in a plane cannot point sideways where it reaches', () {
      final five = sixAxis(5), s5 = ArmSolver(five, sixJoints(five));
      final from = {'j1': 0.0, 'j2': 0.3, 'j3': 0.8, 'j4': 0.0, 'j5': 0.6};
      final down = s5.planPose(from, (0.28, 0.1, 0.12), point: pointings['down']);
      expect(deg(s5.pose(down.path.last).point, (0, 0, -1)), lessThan(ArmSolver.pointNear));

      final four = ArmShape('four', [
        ArmStep((0, 0, 0.1), joint: 'a'),
        ArmStep((0, 0, 0.05), joint: 'b', axis: (0, 1, 0)),
        ArmStep((0, 0, 0.15), joint: 'c', axis: (0, 1, 0)),
        ArmStep((0, 0, 0.15), joint: 'd', axis: (0, 1, 0)),
        ArmStep((0, 0, 0.05)),
      ]);
      final s4 = ArmSolver(four, sixJoints(four));
      final q = {'a': 0.0, 'b': 0.4, 'c': 0.8, 'd': 0.6};
      expect(s4.planPose(q, (0.2, 0, 0.1), point: pointings['down']).path, isNotEmpty);
      final side = s4.planPose(q, (0.2, 0, 0.1), point: pointings['left']);
      expect(side.path, isEmpty);
      expect(side.cannotPoint, isTrue);
      expect(s4.planPose(q, (2, 0, 0), point: pointings['down']).nearest, isNotNull); // too far is still too far
    });

    test('approach: told in the JSON, kept there and back; all 0 is not told; a broken one leaves the arm out', () {
      final a = ArmShape('x', sixAxis().steps, approach: (1, 0, 0));
      expect(ArmShape.parse(a.toJson())!.approach, (1.0, 0.0, 0.0));
      final zero = ArmShape.parse({...a.toJson(), 'approach': [0, 0, 0]}); // as a ROS message sends "not told"
      expect(zero, isNotNull);
      expect(zero!.approach, isNull);
      expect(ArmShape.parse({...a.toJson(), 'approach': 'x'}), isNull);
    });
  });

  test('the list of joints: an arm is merged with its device', () {
    expect(JointList.parse(jointInfo(armConfig()))!.arms.single.name, 'arm');
    final own = JointList.parse({
      'joints': [{'name': 'a', 'min': -1, 'max': 1}],
      'arms': [
        {'name': 'x', 'steps': [{'xyz': [0, 0, 1], 'joint': 'a'}]},
        {'name': 'y', 'steps': [{'xyz': [0, 0, 1], 'joint': 'not there'}]},
      ],
    })!;
    expect([for (final a in JointList.merge([own, JointList.parse(jointInfo(armConfig()))!]).arms) a.name], ['x', 'arm']);
    expect(JointList.parse({'joints': []})!.toJson().containsKey('arms'), isFalse);
  });

  group('the tools', () {
    late Server server;
    setUp(() async {
      server = await startServer();
      expect(await server.llm.changePermissions({'allow_motion': true}), isNull);
    });
    tearDown(() => server.stop());
    Future<ToolResult> call(String name, Map<String, dynamic> args) => server.llm.tools.call(name, args, caller: 'test');
    Future<List<String>> names() async => [for (final t in await server.llm.tools.list()) t.name];

    test('move_arm: slow, all joints together, and it says where the tip is', () async {
      final r = await robot(server, cfg: armConfig());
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
      final r = await robot(server, cfg: armConfig());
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
      final r = await robot(server, cfg: armConfig());
      final res = await call(MotionTools.setGripper, {'open_percent': 80});
      expect(res.text, contains('80% open'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(((r.servo.last['points'] as List).first['positions'] as List).single, closeTo(math.pi * 0.3, 1e-6));
      expect((await call(BuiltinTools.getStatus, {})).text, contains('"gripper_open_percent":80'));
      describe(r.c, {'modes': {'servos': true}, 'servos': {'joints': {'arm_joint_1': {}}}});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await names(), isNot(contains(MotionTools.moveArm)));
      expect((await call(MotionTools.moveArm, {'up_m': 0.01})).reason, ToolReason.noArm);
      await r.close();
    });

    test('move_arm_to: to a place; smabo\'s arm is not offered a way to point; at most 0.2 m from now', () async {
      final r = await robot(server, cfg: armConfig());
      final def = (await server.llm.tools.list()).firstWhere((t) => t.name == MotionTools.moveArmTo);
      expect((def.inputSchema['properties'] as Map).keys, isNot(contains('point')));
      expect(def.description, contains('cannot choose which way the gripper points'));
      final now = ArmSolver(arm, joints()).tip(at(0, 40 * math.pi / 180, 50 * math.pi / 180));
      final res = await call(MotionTools.moveArmTo, {'forward_m': now.$1, 'left_m': now.$2 + 0.01, 'up_m': now.$3 + 0.02});
      expect(res.ok, isTrue, reason: res.text);
      expect(res.text, contains('0.020 m up'));
      expect((await call(MotionTools.moveArmTo, {'forward_m': now.$1, 'left_m': now.$2, 'up_m': now.$3, 'point': 'down'})).reason,
          contains('cannot choose which way'));
      expect((await call(MotionTools.moveArmTo, {'forward_m': now.$1 + 0.3, 'left_m': now.$2, 'up_m': now.$3})).reason,
          contains('at most 0.2 m'));
      expect((await call(BuiltinTools.getStatus, {})).text, contains('"tip_points"'));
      await r.close();
    });

    test('a 6-axis arm of another device: point and twist_deg are offered and work', () async {
      final dev = await mcu(server);
      final six = sixAxis();
      dev.send(pub('/joint_info', {
        'enabled': true,
        'joints': [
          for (final n in six.joints) {'name': n, 'type': 'revolute', 'min': -3.14, 'max': 3.14, 'enabled': true}
        ],
        'arms': [six.toJson()],
      }));
      final from = {'j1': 0.0, 'j2': 0.3, 'j3': 0.8, 'j4': 0.0, 'j5': 0.6, 'j6': 0.0};
      dev.send(pub('/joint_states', {'name': from.keys.toList(), 'position': from.values.toList()}));
      await until(() => server.llm.tools.motion.servosOn);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final def = (await server.llm.tools.list()).firstWhere((t) => t.name == MotionTools.moveArmTo);
      expect((def.inputSchema['properties'] as Map).keys, containsAll(['point', 'twist_deg']));
      // too high to point down there (the wrist cannot reach above it)
      final tip = ArmSolver(six, sixJoints(six)).tip(from);
      final no = await call(MotionTools.moveArmTo, {'forward_m': tip.$1, 'left_m': tip.$2, 'up_m': tip.$3 - 0.05, 'point': 'down'});
      expect(no.reason, ToolReason.armCannotPoint);
      final res = await call(MotionTools.moveArmTo, {'forward_m': 0.25, 'left_m': 0.0, 'up_m': 0.25, 'point': 'down'});
      expect(res.ok, isTrue, reason: res.text);
      expect(res.text, contains('pointing down'));
      final turn = await call(MotionTools.moveArm, {'twist_deg': 20});
      expect(turn.ok, isTrue, reason: turn.text);
      await dev.close();
    });

    test('stop ends it on the way', () async {
      final r = await robot(server, cfg: armConfig());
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
      final r = await robot(server, cfg: armConfig());
      final a = await app(server);
      var asked = 0;
      final answering = Timer.periodic(const Duration(milliseconds: 20), (_) {
        for (final f in a.inbox.where((f) => f['topic'] == '/camera/snapshot')) {
          asked++;
          a.send(pub('/camera/snapshot/result',
              {'id': data(f)['id'], 'status': 'succeeded', 'mime': 'image/jpeg', 'data': 'AAAA'}));
        }
        a.inbox.clear();
      });
      final no = await call(MotionTools.setGripper, {'open_percent': 10, 'photo': true});
      expect(no.ok, isTrue);
      expect((no.image, asked), (null, 0));
      expect(no.text, contains(ToolReason.cameraNotAllowed));
      await server.llm.changePermissions({'allow_camera': true});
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
