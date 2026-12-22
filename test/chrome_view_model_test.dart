import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/ui/chrome_view_model.dart';

void main() {
  test('hides after the set seconds and comes back on a touch', () {
    fakeAsync((t) {
      final settings = ValueNotifier((true, 5));
      final vm = ChromeViewModel(changes: settings, autoHide: () => settings.value);
      expect(vm.visible, isTrue);
      t.elapse(const Duration(seconds: 4));
      expect(vm.visible, isTrue);
      t.elapse(const Duration(seconds: 1));
      expect(vm.visible, isFalse);
      vm.poke();
      expect(vm.visible, isTrue);
      t.elapse(const Duration(seconds: 5));
      expect(vm.visible, isFalse);
    });
  });

  test('turning auto-hide off shows them and stops the count', () {
    fakeAsync((t) {
      final settings = ValueNotifier((true, 2));
      final vm = ChromeViewModel(changes: settings, autoHide: () => settings.value);
      t.elapse(const Duration(seconds: 2));
      expect(vm.visible, isFalse);
      settings.value = (false, 2);
      expect(vm.visible, isTrue);
      t.elapse(const Duration(seconds: 10));
      expect(vm.visible, isTrue);
    });
  });
}
