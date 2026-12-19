// Shared width and Latin-case folding for history tag names and search.
final _latin = RegExp(r'\p{Script=Latin}+', unicode: true);
final _whitespace = RegExp(r'[\s\u0085]+', unicode: true);
final _widthVariants = RegExp(r'[\u3000\uff01-\uffee]');

const _halfWidth =
    '。「」、・ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン゙゚ㅤㄱㄲㄳㄴㄵㄶㄷㄸㄹㄺㄻㄼㄽㄾㄿㅀㅁㅂㅃㅄㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ﾿￀￁ㅏㅐㅑㅒㅓㅔ￈￉ㅕㅖㅗㅘㅙㅚ￐￑ㅛㅜㅝㅞㅟㅠ￘￙ㅡㅢㅣ';
const _wideSymbols = '¢£¬¯¦¥₩';
const _narrowSymbols = '│←↑→↓■○';

const _specialLatinFolds = {
  'İ': 'i\u0307',
  'ß': 'ss',
  'ŉ': 'ʼn',
  'ſ': 's',
  'ǰ': 'ǰ',
  'ẖ': 'ẖ',
  'ẗ': 'ẗ',
  'ẘ': 'ẘ',
  'ẙ': 'ẙ',
  'ẚ': 'aʾ',
  'ẛ': 'ṡ',
  'ẞ': 'ss',
  'ﬀ': 'ff',
  'ﬁ': 'fi',
  'ﬂ': 'fl',
  'ﬃ': 'ffi',
  'ﬄ': 'ffl',
  'ﬅ': 'st',
  'ﬆ': 'st',
};
final _specialLatin = RegExp('[${_specialLatinFolds.keys.join()}]');

const _voicedKana = {
  'ｦﾞ': 'ヺ',
  'ｳﾞ': 'ヴ',
  'ｶﾞ': 'ガ',
  'ｷﾞ': 'ギ',
  'ｸﾞ': 'グ',
  'ｹﾞ': 'ゲ',
  'ｺﾞ': 'ゴ',
  'ｻﾞ': 'ザ',
  'ｼﾞ': 'ジ',
  'ｽﾞ': 'ズ',
  'ｾﾞ': 'ゼ',
  'ｿﾞ': 'ゾ',
  'ﾀﾞ': 'ダ',
  'ﾁﾞ': 'ヂ',
  'ﾂﾞ': 'ヅ',
  'ﾃﾞ': 'デ',
  'ﾄﾞ': 'ド',
  'ﾊﾞ': 'バ',
  'ﾊﾟ': 'パ',
  'ﾋﾞ': 'ビ',
  'ﾋﾟ': 'ピ',
  'ﾌﾞ': 'ブ',
  'ﾌﾟ': 'プ',
  'ﾍﾞ': 'ベ',
  'ﾍﾟ': 'ペ',
  'ﾎﾞ': 'ボ',
  'ﾎﾟ': 'ポ',
  'ﾜﾞ': 'ヷ',
};

String foldHistoryWidth(String value) {
  if (!_widthVariants.hasMatch(value)) return value;
  final folded = StringBuffer();
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit == 0x3000) {
      folded.write(' ');
    } else if (unit >= 0xff01 && unit <= 0xff5e) {
      folded.writeCharCode(unit - 0xfee0);
    } else if (unit >= 0xff61 && unit <= 0xffdc) {
      final voiced = i + 1 < value.length
          ? _voicedKana[value.substring(i, i + 2)]
          : null;
      if (voiced != null) {
        folded.write(voiced);
        i++;
      } else {
        folded.write(_halfWidth[unit - 0xff61]);
      }
    } else if (unit >= 0xffe0 && unit <= 0xffe6) {
      folded.write(_wideSymbols[unit - 0xffe0]);
    } else if (unit >= 0xffe8 && unit <= 0xffee) {
      folded.write(_narrowSymbols[unit - 0xffe8]);
    } else {
      folded.writeCharCode(unit);
    }
  }
  return folded.toString();
}

String foldHistoryLatinCase(String value) =>
    value.replaceAllMapped(_latin, (match) {
      final run = match.group(0)!;
      return run
          .replaceAllMapped(
            _specialLatin,
            (letter) => _specialLatinFolds[letter.group(0)]!,
          )
          .toLowerCase();
    });

String collapseHistoryWhitespace(String value) =>
    value.replaceAll(_whitespace, ' ').trim();

String historyTagKey(String name) =>
    foldHistoryLatinCase(collapseHistoryWhitespace(foldHistoryWidth(name)));
