/// 见过的用户名。用户编号全局唯一，换账号也不会串。只在内存里。
final _usernames = <int, String>{};

/// 联系人头像的取色种子，所有显示同一个人的地方都用它，颜色才一致。
///
/// 列表里有用户名，传进来会顺便记下；聊天顶栏、通话界面只知道编号，不传就用记下的。
/// 不能用显示名：改备注后颜色会变，各处也不一定同时更新。
String contactAvatarSeed(int userId, [String? username]) {
  if (username != null && username.isNotEmpty) _usernames[userId] = username;
  return '$userId-${_usernames[userId] ?? ''}';
}
