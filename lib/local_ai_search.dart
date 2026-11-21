import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

/// Exact dot products in a persistent background isolate. A bounded prefix cache
/// avoids SQLite/BLOB decoding on warm searches without approximate recall loss.
class AiVectorWorker {
  Isolate? _isolate;
  ReceivePort? _receive;
  SendPort? _send;
  final pending=<int,Completer<Map<String,dynamic>>>{};
  int serial=0;
  Future<void>? _starting;
  Completer<void>? _ready;
  int _epoch=0;
  Future<void> _start() async {
    if(_send!=null)return;
    if(_starting!=null)return _starting;
    final epoch=_epoch;
    final ready=Completer<void>();_ready=ready;_starting=ready.future;
    final receive=ReceivePort();_receive=receive;
    receive.listen((message){
      if(epoch!=_epoch)return;
      if(message is SendPort){_send=message;if(!ready.isCompleted)ready.complete();return;}
      final value=Map<String,dynamic>.from(message as Map);
      final completer=pending.remove(value['request']);
      if(value['error']!=null){completer?.completeError(StateError(value['error'] as String));}
      else {completer?.complete(value);}
    });
    try{
      final spawned=await Isolate.spawn(_vectorMain,receive.sendPort);
      if(epoch!=_epoch){spawned.kill(priority:Isolate.immediate);return;}
      _isolate=spawned;
    }catch(e,stack){receive.close();if(!ready.isCompleted)ready.completeError(e,stack);}
    return ready.future;
  }
  Future<Map<String,dynamic>> request(Map<String,dynamic> data) async {
    final epoch=_epoch;
    await _start();
    if(epoch!=_epoch||_send==null)throw StateError('أُغلق عامل البحث');
    final id=++serial;final completer=Completer<Map<String,dynamic>>();pending[id]=completer;
    _send!.send({...data,'request':id});return completer.future;
  }
  void close(){
    _epoch++;
    _isolate?.kill(priority:Isolate.immediate);_receive?.close();_send=null;_isolate=null;_starting=null;
    if(_ready!=null&&!_ready!.isCompleted)_ready!.complete();_ready=null;
    for(final waiter in pending.values){waiter.completeError(StateError('أُغلق عامل البحث'));}pending.clear();
  }
}
void _vectorMain(SendPort reply) {
  final inbox=ReceivePort();reply.send(inbox.sendPort);
  final cache=<({List<int> ids,List<String> keys,ByteData vectors})>[];
  String? version;
  var used=0,capacity=0,lastCached=0;
  var cachedComplete=false,overflow=false,k=8;
  List<double> query=[];
  Set<String>? allowed;
  final best=<({int id,String key,double score})>[];
  void score(List<int> ids,List<String> keys,ByteData vectors) {
    if(vectors.lengthInBytes!=ids.length*1024*4)throw const FormatException('Invalid vector page size');
    for(var row=0;row<ids.length;row++) {
      if(allowed!=null&&!allowed!.contains((jsonDecode(keys[row]) as List).first))continue;
      var value=0.0;final offset=row*1024*4;
      for(var col=0;col<1024;col++){value+=query[col]*vectors.getFloat32(offset+col*4,Endian.little);}
      if(!value.isFinite)throw const FormatException('Non-finite vector score');
      if(best.length>=k&&value<=best.last.score)continue;
      final duplicate=best.indexWhere((v)=>v.key==keys[row]);
      if(duplicate>=0){if(best[duplicate].score>=value)continue;best.removeAt(duplicate);}
      best.add((id:ids[row],key:keys[row],score:value));best.sort((a,b)=>b.score.compareTo(a.score));
      if(best.length>k)best.removeLast();
    }
  }
  inbox.listen((input){
    final message=Map<String,dynamic>.from(input as Map);final id=message['request'];
    try {
      switch(message['op']) {
        case 'begin':
          final next=message['version'] as String;final cap=message['capacity'] as int;
          if(version!=next||capacity!=cap){cache.clear();used=0;lastCached=0;cachedComplete=false;overflow=false;version=next;capacity=cap;}
          query=(message['query'] as List).cast<double>();k=message['limit'] as int;
          if(query.length!=1024||k<1)throw const FormatException('Invalid vector query');
          allowed=(message['documentIds'] as List?)?.cast<String>().toSet();
          best.clear();for(final page in cache){score(page.ids,page.keys,page.vectors);}
          reply.send({'request':id,'after':lastCached,'complete':cachedComplete});
        case 'page':
          final ids=(message['ids'] as List).cast<int>();final keys=(message['keys'] as List).cast<String>();
          final buffer=(message['vectors'] as TransferableTypedData).materialize();final data=ByteData.view(buffer);
          score(ids,keys,data);
          if(!overflow&&used+data.lengthInBytes+keys.fold<int>(0,(n,key)=>n+key.length*2+32)<=capacity){
            cache.add((ids:ids,keys:keys,vectors:data));used+=data.lengthInBytes+keys.fold<int>(0,(n,key)=>n+key.length*2+32);
            if(ids.isNotEmpty)lastCached=ids.last;
          }else{overflow=true;}
          reply.send({'request':id});
        case 'finish':
          cachedComplete=!overflow;
          reply.send({'request':id,'results':best.map((v)=>{'id':v.id,'score':v.score}).toList(),'cachedBytes':used});
        default:throw const FormatException('Invalid worker operation');
      }
    }catch(e){reply.send({'request':id,'error':'$e'});}
  });
}
