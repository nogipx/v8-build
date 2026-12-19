import 'dart:js_interop';

@JS('compute')
external set compute(JSFunction fn);

void main() {
  compute = ((int value) => value * 2).toJS;
}
