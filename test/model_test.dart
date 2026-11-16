import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/model.dart';
import 'package:albaynat_true_rebuild/reader_store.dart';

void main(){
  test('legacy newline escaping is lossless',(){
    const body='الأول\nالثاني';
    expect(restoreLiteralNewLines(flattenLiteralNewLines(body)),body);
  });
  test('original text split separates material and paragraph',(){
    final rows=parseOriginalRows('685^000^عنوان\\nتاريخ\n685^001^نص\\nسطر ثان\n');
    expect(rows.length,2);
    expect(rows[0]['code'],'685');
    expect(rows[1]['sequence'],'001');
    expect(rows[1]['body'],'نص\nسطر ثان');
  });
  test('multi-category values are not collapsed into one name',(){
    expect(splitCategoryNames('كلمات|خطابات|دروس'),['كلمات','خطابات','دروس']);
    expect(splitCategoryNames('سلسلة المحاضرات الرمضانية / محاضرات 1440|سلسلة أخرى').length,2);
  });
  test('Arabic search modes normalize vowel marks and whitespace consistently',(){
    expect(matchesArabicSearch('إنَّ\nاللهَ هو الرَّحمن','ان الله',mode:'phrase'),isTrue);
    expect(matchesArabicSearch('أَلِف كلمة باء','باء الف'),isTrue);
    expect(matchesArabicSearch('أَلِف كلمة باء','باء الف',mode:'phrase'),isFalse);
    expect(matchesArabicSearch('أَلِف كلمة باء','غيرموجود باء',mode:'any'),isTrue);
    expect(matchesArabicSearch('نص','َُ'),isFalse);
  });
  test('highlight offsets preserve original Arabic diacritics and Unicode',(){
    const text='😀 إِلَى الْقُرْآنِ ثم قرآن';
    final ranges=arabicMatchRanges(text,'الي القران');
    expect(ranges,hasLength(1));
    expect(text.substring(ranges.single.start,ranges.single.end),'إِلَى الْقُرْآنِ');
    expect(ranges.single.start,3);
    expect(arabicMatchRanges(text,'َُ'),isEmpty);
    expect(arabicMatchRanges('القرآن الكريم','قران الكريم',mode:'all'),hasLength(2));
  });
  test('overlapping highlights merge without duplicating selected text',(){
    final ranges=arabicMatchRanges('الله','الله لله',mode:'any');
    expect(ranges,[(start:0,end:4)]);
  });
  test('search excerpts include a match beyond the paragraph opening',(){
    final text='${'مقدمة '*100}علامةنادرة ${'نهاية '*100}';
    final excerpt=searchExcerpt(text,'علامةنادرة');
    expect(excerpt,contains('علامةنادرة'));
    expect(excerpt,startsWith('…'));
    expect(excerpt.length,lessThanOrEqualTo(232));
  });
}
