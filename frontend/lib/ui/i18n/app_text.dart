import 'app_language_provider.dart';

class AppText {
  final AppLanguage language;

  const AppText(this.language);

  String t(String key) {
    final table = language == AppLanguage.zh ? _zh : _en;
    return table[key] ?? key;
  }

  static const Map<String, String> _en = {
    'profile_title': 'Profile',
    'not_logged_in': 'Not logged in',
    'load_failed': 'Load failed',
    'retry': 'Retry',
    'basic_info': 'Basic Information',
    'username': 'Username',
    'nickname': 'Nickname',
    'not_set': 'Not set',
    'phone': 'Phone',
    'account_info': 'Account',
    'register_time': 'Registered At',
    'last_login': 'Last Login',
    'never_logged_in': 'Never logged in',
    'appearance_settings': 'Appearance',
    'theme_style': 'Theme',
    'theme_classic': 'Default (Follow System)',
    'theme_dark_tech': 'Dark Tech',
    'language_settings': 'Language',
    'language': 'Language',
    'language_english': 'English',
    'language_chinese': 'Chinese',
    'edit_nickname': 'Edit Nickname',
    'nickname_hint': 'Enter nickname',
    'cancel': 'Cancel',
    'confirm': 'Confirm',
    'saving': 'Saving...',
    'nickname_updated': 'Nickname updated',
    'update_failed': 'Update failed',
    'pick_from_gallery': 'Choose from Gallery',
    'take_photo': 'Take Photo',
    'uploading_avatar': 'Uploading avatar...',
    'avatar_updated': 'Avatar updated',
    'upload_failed': 'Upload failed',
    'logout_title': 'Sign Out',
    'logout_confirm': 'Are you sure you want to sign out?',
  };

  static const Map<String, String> _zh = {
    'profile_title': '个人中心',
    'not_logged_in': '未登录',
    'load_failed': '加载失败',
    'retry': '重试',
    'basic_info': '基本信息',
    'username': '用户名',
    'nickname': '昵称',
    'not_set': '未设置',
    'phone': '手机号',
    'account_info': '账号信息',
    'register_time': '注册时间',
    'last_login': '最后登录',
    'never_logged_in': '从未登录',
    'appearance_settings': '界面设置',
    'theme_style': '界面风格',
    'theme_classic': '默认风格（跟随系统）',
    'theme_dark_tech': '暗色科技',
    'language_settings': '语言设置',
    'language': '语言',
    'language_english': '英文',
    'language_chinese': '中文',
    'edit_nickname': '编辑昵称',
    'nickname_hint': '请输入昵称',
    'cancel': '取消',
    'confirm': '确定',
    'saving': '保存中...',
    'nickname_updated': '昵称更新成功',
    'update_failed': '更新失败',
    'pick_from_gallery': '从相册选择',
    'take_photo': '拍照',
    'uploading_avatar': '上传头像中...',
    'avatar_updated': '头像更新成功',
    'upload_failed': '上传失败',
    'logout_title': '退出登录',
    'logout_confirm': '确定要退出登录吗？',
  };
}
