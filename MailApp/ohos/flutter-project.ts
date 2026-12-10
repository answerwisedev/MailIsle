import path from 'path';

export function flutterProjectPath(): string {
  return path.join(__dirname, '.dart_tool', 'flutter-project');
}
