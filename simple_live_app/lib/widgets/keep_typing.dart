import 'package:flutter/widgets.dart';

/// 搜索以后光标留在输入框里，可以接着改词再搜。
///
/// 输入框没设 [TextField.onEditingComplete] 时，按回车（手机上的搜索键）之后
/// 会主动失去焦点，手机键盘也跟着收起，想再改一个字都得重新点输入框。
/// 把它交给 [TextField.onEditingComplete] 就不会失焦，输入法正在拼的字也照样先上屏。
VoidCallback keepTyping(TextEditingController text) => text.clearComposing;
