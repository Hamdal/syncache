/// Compiles a store glob pattern (`*` any characters, `?` one character)
/// into an anchored [RegExp]. Every other character matches literally.
RegExp globToRegExp(String pattern) {
  final body =
      RegExp.escape(pattern).replaceAll(r'\*', '.*').replaceAll(r'\?', '.');
  return RegExp('^$body\$', dotAll: true);
}
