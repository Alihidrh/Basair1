import 'package:flutter/material.dart';
import 'model.dart';
import 'original_theme.dart';

/// Null means unrestricted; independent dimensions combine with AND, while
/// selecting a parent type includes all of its descendant series.
bool matchesCategory(LibraryItem item,int? selected,List<Category> categories) {
  if(selected==null)return true;
  final ids=<int>{selected};
  var changed=true;
  while(changed) {
    changed=false;
    for(final c in categories) {
      if(c.parentId!=null&&ids.contains(c.parentId)&&ids.add(c.id))changed=true;
    }
  }
  return item.categories.any((c)=>ids.contains(c.id));
}

class ContentFilters extends StatelessWidget {
  const ContentFilters({super.key,required this.categories,required this.type,required this.year,
    required this.occasion,required this.onType,required this.onYear,required this.onOccasion,required this.onReset});
  final List<Category> categories;
  final int? type,year,occasion;
  final ValueChanged<int?> onType,onYear,onOccasion;
  final VoidCallback onReset;
  @override Widget build(BuildContext context) {
    Widget dropdown(String label,String dimension,int? value,ValueChanged<int?> changed,double width) {
      final options=categories.where((c)=>c.dimension==dimension && (c.count>0 || c.id==value || dimension=='type'&&c.parentId==null)).toList();
      if(dimension=='year')options.sort((a,b)=>b.name.compareTo(a.name));
      return SizedBox(width:width,child:InputDecorator(decoration:InputDecoration(labelText:label,filled:true,
        fillColor:Theme.of(context).colorScheme.surface,labelStyle:const TextStyle(color:originalGold,fontSize:19),
        enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(10),borderSide:const BorderSide(color:originalGold)),
        contentPadding:const EdgeInsets.symmetric(horizontal:12,vertical:4)),
        child:DropdownButtonHideUnderline(child:DropdownButton<int>(key:Key('filter-$dimension'),
          value:options.any((c)=>c.id==value)?value:0,isExpanded:true,menuMaxHeight:400,
          dropdownColor:Theme.of(context).colorScheme.surface,icon:const Icon(Icons.arrow_drop_down,color:originalNavy),
          style:TextStyle(fontFamily:Theme.of(context).textTheme.bodyMedium?.fontFamily,color:Theme.of(context).colorScheme.onSurface,fontSize:20),
          items:[const DropdownMenuItem(value:0,child:Text('الكل — اختياري')),
            for(final c in options)DropdownMenuItem(value:c.id,child:Text(c.path,maxLines:1,overflow:TextOverflow.ellipsis))],
          onChanged:(v)=>changed(v==0?null:v)))));
    }
    return LayoutBuilder(builder:(_,box) {
      final width=box.maxWidth>=720?(box.maxWidth-84)/3:(box.maxWidth>=460?(box.maxWidth-12)/2:box.maxWidth);
      return Padding(padding:const EdgeInsets.symmetric(vertical:12),child:Wrap(spacing:10,runSpacing:14,crossAxisAlignment:WrapCrossAlignment.center,children:[
        dropdown('النوع','type',type,onType,width),dropdown('السنة','year',year,onYear,width),dropdown('المناسبة','occasion',occasion,onOccasion,width),
        IconButton(key:const Key('reset-content-filters'),tooltip:'إلغاء الفلترة',onPressed:onReset,icon:const Icon(Icons.filter_alt_off,color:originalGold)),
      ]));
    });
  }
}
