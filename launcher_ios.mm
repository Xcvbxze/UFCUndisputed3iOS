#import <UIKit/UIKit.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <copyfile.h> // Build 43: APFS clone import (near-zero extra space)
#include <Block.h> // Build 44: heap-copy progress block (MRC stack-block crash)
#include <errno.h>
#include <string.h>
#include <fcntl.h> // Build 45: POSIX pread/write for ISO install
#include <unistd.h>
#include <sys/stat.h>
// === UFC41 INFLATE/ZIP CORE BEGIN ===
// Build 41: own ZIP + raw DEFLATE reader for mod import. No external
// library: the app has no unzip API and linking libz would need build
// changes. Plain C so it can be unit-tested off-device. Supports stored
// and deflate entries, ZIP64 sizes/offsets, data descriptors (sizes come
// from the central directory), CRC32 verification by the caller.
// Encrypted, bzip2, LZMA and other methods are rejected by the caller.
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
typedef int (*UFC41ReadFn)(void*ctx,uint8_t*buf,size_t cap,size_t*outLen);
typedef int (*UFC41WriteFn)(void*ctx,const uint8_t*buf,size_t len);
typedef struct{
 UFC41ReadFn read; void*readCtx;
 uint8_t inBuf[65536]; size_t inLen,inPos; int inDone;
 uint32_t bitBuf; int bitCnt;
 uint8_t window[32768]; size_t winPos;
 uint8_t outBuf[65536]; size_t outLen;
 UFC41WriteFn write; void*writeCtx;
 uint64_t totalOut; int err;
}UFC41Inflate;
static int UFC41Fill(UFC41Inflate*s){
 if(s->inPos<s->inLen)return 1;
 if(s->inDone)return 0;
 size_t n=0;
 if(!s->read(s->readCtx,s->inBuf,sizeof(s->inBuf),&n)){s->err=1;return 0;}
 if(n==0){s->inDone=1;return 0;}
 s->inLen=n;s->inPos=0;return 1;}
static int UFC41Byte(UFC41Inflate*s){
 if(!UFC41Fill(s))return -1;
 return s->inBuf[s->inPos++];}
static int UFC41Bits(UFC41Inflate*s,int need){
 while(s->bitCnt<need){
  int b=UFC41Byte(s);
  if(b<0){s->err=1;return 0;}
  s->bitBuf|=(uint32_t)b<<s->bitCnt;
  s->bitCnt+=8;}
 int v=(int)(s->bitBuf&((need==32)?0xFFFFFFFFu:((1u<<need)-1u)));
 s->bitBuf>>=need;s->bitCnt-=need;
 return v;}
static int UFC41Flush(UFC41Inflate*s){
 if(s->outLen==0)return 1;
 if(!s->write(s->writeCtx,s->outBuf,s->outLen)){s->err=1;return 0;}
 s->outLen=0;return 1;}
static int UFC41Emit(UFC41Inflate*s,uint8_t b){
 s->window[s->winPos]=b;
 s->winPos=(s->winPos+1)&32767;
 s->outBuf[s->outLen++]=b;
 s->totalOut++;
 if(s->outLen==sizeof(s->outBuf))return UFC41Flush(s);
 return 1;}
typedef struct{uint16_t counts[16];uint16_t symbols[288];}UFC41Huff;
static int UFC41HuffBuild(UFC41Huff*h,const uint8_t*lengths,int n){
 memset(h,0,sizeof(*h));
 for(int i=0;i<n;i++){
  if(lengths[i]>15)return 0;
  h->counts[lengths[i]]++;}
 if(h->counts[0]==n)return 0;
 int left=1;
 for(int len=1;len<16;len++){
  left<<=1;left-=h->counts[len];
  if(left<0)return 0;}
 uint16_t offs[16]={0};
 for(int len=1;len<15;len++)offs[len+1]=offs[len]+h->counts[len];
 for(int i=0;i<n;i++)
  if(lengths[i])h->symbols[offs[lengths[i]]++]=(uint16_t)i;
 return 1;}
static int UFC41HuffDecode(UFC41Inflate*s,const UFC41Huff*h){
 int code=0,first=0,index=0;
 for(int len=1;len<16;len++){
  code|=UFC41Bits(s,1);
  if(s->err)return -1;
  int count=h->counts[len];
  if(code-first<count)return h->symbols[index+(code-first)];
  index+=count;first=(first+count)<<1;code<<=1;}
 s->err=1;return -1;}
static const uint16_t UFC41LenBase[29]={3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258};
static const uint8_t UFC41LenExtra[29]={0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0};
static const uint16_t UFC41DistBase[30]={1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577};
static const uint8_t UFC41DistExtra[30]={0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13};
static int UFC41InflateBlock(UFC41Inflate*s,const UFC41Huff*lit,const UFC41Huff*dist){
 for(;;){
  int sym=UFC41HuffDecode(s,lit);
  if(sym<0)return 0;
  if(sym<256){
   if(!UFC41Emit(s,(uint8_t)sym))return 0;}
  else if(sym==256)return 1;
  else{
   int li=sym-257;
   if(li>=29){s->err=1;return 0;}
   int length=UFC41LenBase[li]+(UFC41LenExtra[li]?UFC41Bits(s,UFC41LenExtra[li]):0);
   if(s->err)return 0;
   int dsym=UFC41HuffDecode(s,dist);
   if(dsym<0||dsym>=30){s->err=1;return 0;}
   int distance=UFC41DistBase[dsym]+(UFC41DistExtra[dsym]?UFC41Bits(s,UFC41DistExtra[dsym]):0);
   if(s->err||distance<1||(uint64_t)distance>s->totalOut){s->err=1;return 0;}
   size_t from=(s->winPos+32768-(size_t)distance)&32767;
   for(int i=0;i<length;i++){
    uint8_t b=s->window[from];
    from=(from+1)&32767;
    if(!UFC41Emit(s,b))return 0;}}}}
static int UFC41InflateRaw(UFC41ReadFn read,void*readCtx,
                           UFC41WriteFn write,void*writeCtx,uint64_t*outTotal){
 UFC41Inflate*s=(UFC41Inflate*)calloc(1,sizeof(UFC41Inflate));
 if(!s)return 0;
 s->read=read;s->readCtx=readCtx;s->write=write;s->writeCtx=writeCtx;
 int ok=0;
 for(;;){
  int finalBlock=UFC41Bits(s,1);
  int type=UFC41Bits(s,2);
  if(s->err)break;
  if(type==0){
   s->bitBuf=0;s->bitCnt=0;
   int lo=UFC41Byte(s),hi=UFC41Byte(s);
   int nlo=UFC41Byte(s),nhi=UFC41Byte(s);
   if(lo<0||hi<0||nlo<0||nhi<0)break;
   int len=lo|(hi<<8);
   if(len!=((~(nlo|(nhi<<8)))&0xFFFF))break;
   int bad=0;
   for(int i=0;i<len;i++){
    int b=UFC41Byte(s);
    if(b<0||!UFC41Emit(s,(uint8_t)b)){bad=1;break;}}
   if(bad)break;}
  else if(type==1||type==2){
   uint8_t litLen[288],distLen[32];
   if(type==1){
    for(int i=0;i<288;i++)litLen[i]=(uint8_t)(i<144?8:(i<256?9:(i<280?7:8)));
    for(int i=0;i<32;i++)distLen[i]=5;}
   else{
    int hlit=UFC41Bits(s,5)+257;
    int hdist=UFC41Bits(s,5)+1;
    int hclen=UFC41Bits(s,4)+4;
    if(s->err||hlit>288||hdist>32)break;
    static const uint8_t order[19]={16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15};
    uint8_t codeLen[19]={0};
    for(int i=0;i<hclen;i++)codeLen[order[i]]=(uint8_t)UFC41Bits(s,3);
    if(s->err)break;
    UFC41Huff codeHuff;
    if(!UFC41HuffBuild(&codeHuff,codeLen,19))break;
    uint8_t all[320]={0};
    int total=hlit+hdist,idx=0,bad=0;
    while(idx<total){
     int sym=UFC41HuffDecode(s,&codeHuff);
     if(sym<0){bad=1;break;}
     if(sym<16)all[idx++]=(uint8_t)sym;
     else if(sym==16){
      if(idx==0){bad=1;break;}
      int rep=3+UFC41Bits(s,2);
      if(s->err||idx+rep>total){bad=1;break;}
      while(rep--){all[idx]=all[idx-1];idx++;}}
     else if(sym==17){
      int rep=3+UFC41Bits(s,3);
      if(s->err||idx+rep>total){bad=1;break;}
      while(rep--)all[idx++]=0;}
     else if(sym==18){
      int rep=11+UFC41Bits(s,7);
      if(s->err||idx+rep>total){bad=1;break;}
      while(rep--)all[idx++]=0;}
     else{bad=1;break;}}
    if(bad||all[256]==0)break;
    memcpy(litLen,all,hlit);
    if(hlit<288)memset(litLen+hlit,0,288-hlit);
    memcpy(distLen,all+hlit,hdist);
    if(hdist<32)memset(distLen+hdist,0,32-hdist);}
   UFC41Huff litHuff,distHuff;
   if(!UFC41HuffBuild(&litHuff,litLen,288))break;
   // A single distance code of length 1 with the other unused is legal;
   // an all-zero distance table is only legal if never used, which the
   // block decoder will reject if a length code appears.
   int distAllZero=1;
   for(int i=0;i<32;i++)if(distLen[i])distAllZero=0;
   if(distAllZero)memset(&distHuff,0,sizeof(distHuff));
   else if(!UFC41HuffBuild(&distHuff,distLen,32))break;
   if(!UFC41InflateBlock(s,&litHuff,&distHuff))break;}
  else break;
  if(finalBlock){ok=!s->err;break;}}
 if(ok)ok=UFC41Flush(s);
 if(outTotal)*outTotal=s->totalOut;
 free(s);
 return ok;}
static uint32_t UFC41CRC32Update(uint32_t crc,const uint8_t*buf,size_t len){
 crc=~crc;
 for(size_t i=0;i<len;i++){
  crc^=buf[i];
  for(int k=0;k<8;k++)crc=(crc>>1)^(0xEDB88320u&(uint32_t)(-(int32_t)(crc&1)));}
 return ~crc;}
// ZIP central-directory parsing (plain C, unit-testable).
typedef struct{
 const uint8_t*name; uint16_t nameLen;
 uint16_t flags,method;
 uint32_t crc;
 uint32_t externalAttrs;
 uint64_t compSize,uncompSize,localOffset;
}UFC41ZipEntry;
typedef int (*UFC41ZipEntryFn)(void*ctx,const UFC41ZipEntry*e);
static uint16_t UFC41Rd16(const uint8_t*p){return (uint16_t)(p[0]|(p[1]<<8));}
static uint32_t UFC41Rd32(const uint8_t*p){
 return (uint32_t)p[0]|((uint32_t)p[1]<<8)|((uint32_t)p[2]<<16)|((uint32_t)p[3]<<24);}
static uint64_t UFC41Rd64(const uint8_t*p){
 return (uint64_t)UFC41Rd32(p)|((uint64_t)UFC41Rd32(p+4)<<32);}
// Find End Of Central Directory in a tail buffer. Returns offset within
// tail, or -1. Outputs entry count, CD size and CD offset (ZIP64 aware
// when the caller passes the zip64 record location via cdOffset64 etc.:
// if fields are maxed, *needZip64 is set and caller reads the zip64
// end record at the locator position reported in *zip64LocatorPos).
static long UFC41ZipFindEOCD(const uint8_t*tail,size_t tailLen,uint64_t fileSize,
                             uint64_t*entries,uint64_t*cdSize,uint64_t*cdOffset,
                             int*needZip64,uint64_t*zip64RecordPos){
 *needZip64=0;
 if(tailLen<22)return -1;
 for(size_t i=tailLen-22;;i--){
  if(UFC41Rd32(tail+i)==0x06054b50u){
   uint16_t comment=UFC41Rd16(tail+i+20);
   if(i+22+comment==tailLen){
    *entries=UFC41Rd16(tail+i+10);
    *cdSize=UFC41Rd32(tail+i+12);
    *cdOffset=UFC41Rd32(tail+i+16);
    if(*entries==0xFFFF||*cdSize==0xFFFFFFFFu||*cdOffset==0xFFFFFFFFu){
     *needZip64=1;
     // ZIP64 locator sits 20 bytes before the EOCD.
     uint64_t eocdPos=fileSize-tailLen+i;
     if(eocdPos<20)return -1;
     // Caller must supply bytes at eocdPos-20; we can only use them if
     // they are inside this tail buffer.
     if(i<20)return -2;
     const uint8_t*loc=tail+i-20;
     if(UFC41Rd32(loc)!=0x07064b50u)return -1;
     *zip64RecordPos=UFC41Rd64(loc+8);}
    return (long)i;}}
  if(i==0)break;}
 return -1;}
static int UFC41ZipParse64Record(const uint8_t*rec,size_t len,
                                 uint64_t*entries,uint64_t*cdSize,uint64_t*cdOffset){
 if(len<56||UFC41Rd32(rec)!=0x06064b50u)return 0;
 *entries=UFC41Rd64(rec+32);
 *cdSize=UFC41Rd64(rec+40);
 *cdOffset=UFC41Rd64(rec+48);
 return 1;}
static int UFC41ZipParseCD(const uint8_t*cd,size_t cdLen,
                           UFC41ZipEntryFn fn,void*ctx){
 size_t pos=0;
 while(pos+46<=cdLen){
  const uint8_t*p=cd+pos;
  if(UFC41Rd32(p)!=0x02014b50u)return 0;
  UFC41ZipEntry e;memset(&e,0,sizeof(e));
  e.flags=UFC41Rd16(p+8);
  e.method=UFC41Rd16(p+10);
  e.crc=UFC41Rd32(p+16);
  e.compSize=UFC41Rd32(p+20);
  e.uncompSize=UFC41Rd32(p+24);
  uint16_t nameLen=UFC41Rd16(p+28);
  uint16_t extraLen=UFC41Rd16(p+30);
  uint16_t commentLen=UFC41Rd16(p+32);
  e.externalAttrs=UFC41Rd32(p+38);
  e.localOffset=UFC41Rd32(p+42);
  if(pos+46+nameLen+extraLen+commentLen>cdLen)return 0;
  e.name=p+46;e.nameLen=nameLen;
  // ZIP64 extra field 0x0001: values appear in fixed order for each
  // field that was maxed out in the fixed part.
  const uint8_t*extra=p+46+nameLen;
  size_t epos=0;
  while(epos+4<=extraLen){
   uint16_t tag=UFC41Rd16(extra+epos);
   uint16_t sz=UFC41Rd16(extra+epos+2);
   if(epos+4+sz>extraLen)break;
   if(tag==0x0001){
    const uint8_t*v=extra+epos+4;
    size_t left=sz;
    if(e.uncompSize==0xFFFFFFFFu&&left>=8){e.uncompSize=UFC41Rd64(v);v+=8;left-=8;}
    if(e.compSize==0xFFFFFFFFu&&left>=8){e.compSize=UFC41Rd64(v);v+=8;left-=8;}
    if(e.localOffset==0xFFFFFFFFu&&left>=8){e.localOffset=UFC41Rd64(v);v+=8;left-=8;}}
   epos+=4+sz;}
  if(!fn(ctx,&e))return 0;
  pos+=46+nameLen+extraLen+commentLen;}
 return pos==cdLen;}
// Given the first bytes of a local header, return data offset relative
// to the header start, or -1 if not a local header.
static long UFC41ZipLocalDataOffset(const uint8_t*hdr,size_t len){
 if(len<30||UFC41Rd32(hdr)!=0x04034b50u)return -1;
 return 30+UFC41Rd16(hdr+26)+UFC41Rd16(hdr+28);}
// === UFC41 INFLATE/ZIP CORE END ===

static dispatch_semaphore_t g_sem; static UIWindow* g_win; static BOOL g_started=NO; static BOOL g_done=NO; static int g_fps=60; static int g_res=720;
// Build 39: every menu row maps to a real SDK cvar (env REX_<CVAR>, applied
// by ApplyEnvironment after ufc_launcher_wait returns) or a real launcher
// action. Rows with no engine support were removed, not faked.
static int g_vsync=1,g_fxaa=1,g_msaa=1,g_letterbox=1,g_safeArea=100,g_dither=1;
// Build 42: upstream draw_resolution_scale defaults to 2 (4x pixels,
// silent heat/crash load). Pin it explicitly; 2x stays a menu choice.
// anisotropic_override: -1=game default, 3=4x, 4=8x, 5=16x (real cvar).
static int g_drawScale=1,g_aniso=4;
static int g_mute=0,g_rumble=1,g_fpsCounter=0,g_thai=1;
static int g_asyncShader=0,g_storeShaders=1,g_skipIncomplete=0,g_depthConvert=0;
static BOOL g_settingsLoaded=NO;
static BOOL g_importing=NO; // Build 40: one import at a time, Play locked during it
static void SaveSettings(void);
static void LoadSettings(void){
 if(g_settingsLoaded)return; g_settingsLoaded=YES;
 NSUserDefaults*d=NSUserDefaults.standardUserDefaults;
 if([d objectForKey:@"ufc39_saved"]){
 g_fps=(int)[d integerForKey:@"ufc39_fps"]; g_res=(int)[d integerForKey:@"ufc39_res"];
 g_vsync=(int)[d integerForKey:@"ufc39_vsync"]; g_fxaa=(int)[d integerForKey:@"ufc39_fxaa"];
 g_msaa=(int)[d integerForKey:@"ufc39_msaa"]; g_letterbox=(int)[d integerForKey:@"ufc39_letterbox"];
 g_safeArea=(int)[d integerForKey:@"ufc39_safe"]; g_dither=(int)[d integerForKey:@"ufc39_dither"];
 g_mute=(int)[d integerForKey:@"ufc39_mute"]; g_rumble=(int)[d integerForKey:@"ufc39_rumble"];
 g_fpsCounter=(int)[d integerForKey:@"ufc39_fpscounter"]; g_thai=(int)[d integerForKey:@"ufc39_thai"];
 g_asyncShader=(int)[d integerForKey:@"ufc39_async"]; g_storeShaders=(int)[d integerForKey:@"ufc39_store"];
 g_skipIncomplete=(int)[d integerForKey:@"ufc39_skip"]; g_depthConvert=(int)[d integerForKey:@"ufc39_depth"];
 if([d objectForKey:@"ufc42_scale"])g_drawScale=(int)[d integerForKey:@"ufc42_scale"];
 if([d objectForKey:@"ufc42_aniso"])g_aniso=(int)[d integerForKey:@"ufc42_aniso"];}
 // 60 Hz = original game speed; below 60 the whole game slows down,
 // above 60 it runs fast-forward, so only 30/60 are offered.
 if(g_fps!=30&&g_fps!=60)g_fps=60; if(g_res<448||g_res>720)g_res=720;
 if(g_safeArea<60||g_safeArea>100)g_safeArea=100;
 if(g_drawScale!=1&&g_drawScale!=2)g_drawScale=1;
 if(g_aniso!=-1&&g_aniso!=3&&g_aniso!=4&&g_aniso!=5)g_aniso=4;
 // Build 42 one-time migration (Jo: unlock 60 + prettier picture):
 // applies the quality bundle once, then the menu owns the values.
 if(![d objectForKey:@"ufc42_quality"]){
  g_fps=60;g_res=720;g_vsync=1;g_fxaa=1;g_msaa=1;g_dither=1;
  g_drawScale=1;g_aniso=4;
  [d setBool:YES forKey:@"ufc42_quality"];SaveSettings();}}
static void SaveSettings(void){
 NSUserDefaults*d=NSUserDefaults.standardUserDefaults;
 [d setBool:YES forKey:@"ufc39_saved"];
 [d setInteger:g_fps forKey:@"ufc39_fps"];[d setInteger:g_res forKey:@"ufc39_res"];
 [d setInteger:g_vsync forKey:@"ufc39_vsync"];[d setInteger:g_fxaa forKey:@"ufc39_fxaa"];
 [d setInteger:g_msaa forKey:@"ufc39_msaa"];[d setInteger:g_letterbox forKey:@"ufc39_letterbox"];
 [d setInteger:g_safeArea forKey:@"ufc39_safe"];[d setInteger:g_dither forKey:@"ufc39_dither"];
 [d setInteger:g_mute forKey:@"ufc39_mute"];[d setInteger:g_rumble forKey:@"ufc39_rumble"];
 [d setInteger:g_fpsCounter forKey:@"ufc39_fpscounter"];[d setInteger:g_thai forKey:@"ufc39_thai"];
 [d setInteger:g_asyncShader forKey:@"ufc39_async"];[d setInteger:g_storeShaders forKey:@"ufc39_store"];
 [d setInteger:g_skipIncomplete forKey:@"ufc39_skip"];[d setInteger:g_depthConvert forKey:@"ufc39_depth"];
 [d setInteger:g_drawScale forKey:@"ufc42_scale"];[d setInteger:g_aniso forKey:@"ufc42_aniso"];
 [d synchronize];}
static void SetEnvInt(const char*name,int v){
 char buf[32]; snprintf(buf,sizeof(buf),"%d",v); setenv(name,buf,1);}
// Single source of truth: menu state -> engine cvars via env.
static void ApplySettingsEnv(void){
 LoadSettings();
 int w=(g_res*16/9)&~1; if(w<640)w=640;
 int h=g_res<480?480:g_res; // video_mode_height range is 480..4095
 // resolution preset parser accepts "WxH" or 480p/540p/720p... only;
 // "512p" does NOT parse (build 35 bug), so send explicit dimensions.
 char res[32]; snprintf(res,sizeof(res),"%dx%d",w,h);
 setenv("REX_RESOLUTION",res,1);
 // Guest video-mode refresh rate (Hz). This paces guest vblank; it is
 // not a hard host frame cap, and the menu says so.
 SetEnvInt("REX_VIDEO_MODE_REFRESH_RATE",g_fps);
 SetEnvInt("REX_VSYNC",g_vsync);
 setenv("REX_SWAP_POST_EFFECT",g_fxaa==2?"fxaa_extreme":(g_fxaa==1?"fxaa":"none"),1);
 SetEnvInt("REX_NATIVE_2X_MSAA",g_msaa);
 SetEnvInt("REX_PRESENT_LETTERBOX",g_letterbox);
 SetEnvInt("REX_PRESENT_ALLOW_OVERSCAN_CUTOFF",g_safeArea<100?1:0);
 SetEnvInt("REX_PRESENT_DITHER",g_dither);
 setenv("REX_PRESENT_EFFECT","bilinear",1); // only effect in this build
 SetEnvInt("REX_DRAW_RESOLUTION_SCALE_X",g_drawScale);
 SetEnvInt("REX_DRAW_RESOLUTION_SCALE_Y",g_drawScale);
 SetEnvInt("REX_RESOLUTION_SCALE",g_drawScale);
 SetEnvInt("REX_ANISOTROPIC_OVERRIDE",g_aniso);
 SetEnvInt("REX_SDL_HIGH_PIXEL_DENSITY",1);
 SetEnvInt("REX_AUDIO_MUTE",g_mute);
 SetEnvInt("REX_HID_RUMBLE_ENABLED",g_rumble);
 SetEnvInt("REX_SHOW_FPS_COUNTER",g_fpsCounter);
 SetEnvInt("REX_ASYNC_SHADER_COMPILATION",g_asyncShader);
 SetEnvInt("REX_STORE_SHADERS",g_storeShaders);
 SetEnvInt("REX_VULKAN_ASYNC_SKIP_INCOMPLETE_FRAMES",g_skipIncomplete);
 SetEnvInt("REX_DEPTH_FLOAT24_CONVERT_IN_PIXEL_SHADER",g_depthConvert);
 setenv("REX_GPU_BACKEND","vulkan",1);
 SetEnvInt("REX_FULLSCREEN",1);}
static NSString* Docs(void){return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,NSUserDomainMask,YES) firstObject];}
static NSString* FindISO(void){
 // Accept .iso AND .img (Jo's game file is rom.img); pick the largest
 // candidate so a stray small .iso never shadows the real game.
 NSString*best=nil; unsigned long long bestSize=0;
 for(NSString*f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:Docs() error:nil]){
  NSString*low=f.lowercaseString;
  if(!([low hasSuffix:@".iso"]||[low hasSuffix:@".img"]))continue;
  unsigned long long sz=[[NSFileManager defaultManager]
   attributesOfItemAtPath:[Docs() stringByAppendingPathComponent:f] error:nil].fileSize;
  if(sz>bestSize){bestSize=sz;best=f;}}
 return best;}
static void LogLine(NSString*msg);
// Build 27: like other ports, create Documents/logs and Documents/user on
// launch and write a launch log into logs/ (visible in Files app).
static BOOL g_foldersReady=NO;
static void EnsureFolders(void){
 if(g_foldersReady)return; g_foldersReady=YES;
 NSFileManager*fm=NSFileManager.defaultManager;
 NSString*logs=[Docs() stringByAppendingPathComponent:@"logs"];
 NSString*user=[Docs() stringByAppendingPathComponent:@"user"];
 NSString*mods=[Docs() stringByAppendingPathComponent:@"mods"];
 NSString*cache=[Docs() stringByAppendingPathComponent:@"cache"];
 [fm createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
 [fm createDirectoryAtPath:user withIntermediateDirectories:YES attributes:nil error:nil];
 [fm createDirectoryAtPath:mods withIntermediateDirectories:YES attributes:nil error:nil];
 [fm createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil];
 setenv("UFC3_LOG_DIR",logs.UTF8String,1);
 setenv("UFC3_USER_DIR",user.UTF8String,1);
 setenv("UFC3_MODS_DIR",mods.UTF8String,1);setenv("MODS_DIR",mods.UTF8String,1);
 // Build 37 settings + anti-stutter, set at launch (before any engine thread starts):
 // persistent shader cache in Documents, async shader compile, vsync off
 // (frame limit still paces), MoltenVK fast paths, quiet MoltenVK logging.
 setenv("UFC3_CACHE_DIR",cache.UTF8String,1);
 // Real cvar env names are REX_<CVAR> (cvar.cpp FlagNameToEnvVar) and
 // ApplyEnvironment runs AFTER ufc_launcher_wait returns, so these land.
 // REX_USER_DATA_ROOT is critical: without it OnConfigurePaths points
 // user_data_root at <app bundle>/userdata, which is read-only on iOS.
 setenv("REX_CACHE_PATH",cache.UTF8String,1);
 setenv("REX_USER_DATA_ROOT",user.UTF8String,1);
 setenv("REX_GPU_BACKEND","vulkan",1);
 setenv("XDG_CACHE_HOME",cache.UTF8String,1);
 // Build 40: a killed import used to leave a multi-GB .importing file
 // (and, with the old Import-mode picker, a second full copy in Inbox)
 // eating disk forever. Clean both at launch; a live import never runs
 // before EnsureFolders, so nothing here can delete an in-progress copy.
 for(NSString*f in [fm contentsOfDirectoryAtPath:Docs() error:nil])
  if([f.lowercaseString hasSuffix:@".importing"]||[f.lowercaseString hasSuffix:@".iso.old"]){
   NSString*lp=[Docs() stringByAppendingPathComponent:f];
   LogLine([NSString stringWithFormat:@"cleanup: removing leftover %@ (%llu bytes)",f,
    [fm attributesOfItemAtPath:lp error:nil].fileSize]);
   [fm removeItemAtPath:lp error:nil];}
 NSString*inbox=[Docs() stringByAppendingPathComponent:@"Inbox"];
 for(NSString*f in [fm contentsOfDirectoryAtPath:inbox error:nil]){
  NSString*low=f.lowercaseString;
  if([low hasSuffix:@".iso"]||[low hasSuffix:@".img"]||[low hasSuffix:@".importing"]){
   NSString*lp=[inbox stringByAppendingPathComponent:f];
   LogLine([NSString stringWithFormat:@"cleanup: removing picker Inbox copy %@ (%llu bytes)",f,
    [fm attributesOfItemAtPath:lp error:nil].fileSize]);
   [fm removeItemAtPath:lp error:nil];}}
 ApplySettingsEnv();
 setenv("MVK_CONFIG_LOG_LEVEL","1",1);
 NSDateFormatter*df=[NSDateFormatter new];
 df.dateFormat=@"yyyy-MM-dd HH:mm:ss";
 NSString*iso=FindISO();
 unsigned long long isoSize=0;
 if(iso)isoSize=[fm attributesOfItemAtPath:[Docs() stringByAppendingPathComponent:iso] error:nil].fileSize;
 NSString*line=[NSString stringWithFormat:@"[%@] UFC 3 build 45 launch | device=%@ iOS=%@ | iso=%@ (%llu bytes) | docs=%@\n",
  [df stringFromDate:NSDate.date],UIDevice.currentDevice.model,
  UIDevice.currentDevice.systemVersion,iso?:@"(none)",isoSize,Docs()];
 NSString*logPath=[logs stringByAppendingPathComponent:@"launch.log"];
 if(![fm fileExistsAtPath:logPath])[fm createFileAtPath:logPath contents:nil attributes:nil];
 NSFileHandle*h=[NSFileHandle fileHandleForWritingAtPath:logPath];
 [h seekToEndOfFile];
 [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
 [h closeFile];
 NSLog(@"[UFC3] %@",line);}
static UIColor* C(CGFloat r,CGFloat g,CGFloat b,CGFloat a){return [UIColor colorWithRed:r green:g blue:b alpha:a];}
static UIColor* Accent(void){return C(.85,.15,.18,1);} // UFC red
static UIColor* Panel(void){return C(.10,.07,.08,.98);}
static UIColor* Track(void){return C(.20,.11,.13,1);}

static NSString* ModsInfo(void); // Build 41 mod manager, defined below

// --- Game install: engine reads an extracted folder (game_data_root), not
// the ISO, and has no mods overlay. So on Play: extract ISO -> Documents/
// assets (once), copy mods/* over it (Thai files win), write ufc3.toml.
//
// Build 28 crash fix: extraction ran on a background queue with NO
// @autoreleasepool. Every 1 MB readDataOfLength: chunk (and every directory
// entry's name/path strings) stayed autoreleased-but-alive until the whole
// ~6.5 GB / 5,311-file extraction finished, so memory ballooned until iOS
// jetsam-killed the app seconds after pressing Play. Now each chunk and each
// entry runs in its own pool, every read/write is bounds- and error-checked,
// NSFileHandle exceptions are caught, free space is checked up front, a
// partial extraction is detected via a completion marker, and every step is
// logged to Documents/logs/launch.log. Failures show an error in the
// launcher instead of crashing.
static NSFileHandle* g_iso; static uint64_t g_base; static long g_files;
static uint64_t g_isoSize; static NSString* g_installError;
// Build 43 (Reborn 30.71 GB mod disc): the old fixed "7 GB free" check
// and 16 GB import cap rejected the modded game, and a too-small free
// space died mid-extraction. Now the XDVDFS tree is scanned first
// (file count + total bytes, bounds-checked), free space is compared
// against the REAL extracted size before a single byte is written,
// progress is reported by bytes, and every refusal is a Thai message
// with numbers instead of a silent crash. The engine still reads an
// extracted folder (game_data_root); it cannot read the ISO directly,
// so extraction stays, but import uses an APFS clone when possible so
// the 30 GB file is not duplicated on disk.
static long g_scanFiles; static uint64_t g_scanBytes;
static uint64_t g_extractDone; static int g_extractPct;
static void (^g_installProgress)(float)=nil;
static unsigned long long FreeSpaceBytes(void){
 NSDictionary*fs=[NSFileManager.defaultManager
  attributesOfFileSystemForPath:Docs() error:nil];
 return [fs[NSFileSystemFreeSize] unsignedLongLongValue];}
static unsigned long long DirSizeBytes(NSString*path){
 unsigned long long total=0;
 NSDirectoryEnumerator*en=[NSFileManager.defaultManager enumeratorAtPath:path];
 for(NSString*f in en)@autoreleasepool{
  NSDictionary*a=[en fileAttributes];
  if([a.fileType isEqualToString:NSFileTypeRegular])total+=a.fileSize;}
 return total;}
static void LogLine(NSString*msg){
 @try{
  NSString*logs=[Docs() stringByAppendingPathComponent:@"logs"];
  [[NSFileManager defaultManager]createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
  NSString*logPath=[logs stringByAppendingPathComponent:@"launch.log"];
  if(![[NSFileManager defaultManager]fileExistsAtPath:logPath])
   [[NSFileManager defaultManager]createFileAtPath:logPath contents:nil attributes:nil];
  NSDateFormatter*df=[NSDateFormatter new];df.dateFormat=@"yyyy-MM-dd HH:mm:ss";
  NSString*line=[NSString stringWithFormat:@"[%@] %@\n",[df stringFromDate:NSDate.date],msg];
  NSFileHandle*h=[NSFileHandle fileHandleForWritingAtPath:logPath];
  [h seekToEndOfFile];[h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];[h synchronizeFile];[h closeFile];
  NSLog(@"[UFC3] %@",msg);
 }@catch(NSException*e){NSLog(@"[UFC3] log failed: %@",e.reason);}}
static uint32_t Rd32(NSData*d,NSUInteger o){
 if(o+4>d.length)return 0;
 uint32_t v; [d getBytes:&v range:NSMakeRange(o,4)]; return v;}
// Build 45: this file is MRC. g_installError used to be assigned
// autoreleased format strings from inside ExtractEntry/ScanEntry
// @autoreleasepools; the pool drained on return, leaving a dangling
// pointer, so the first install error (e.g. a Reborn entry past EOF)
// crashed the app instead of showing the Thai message. Always retain.
static void SetInstallError(NSString*e){
 if(g_installError!=e){[g_installError release];g_installError=[e retain];}}
static int g_isoFd=-1;
static BOOL ReadExactAt(uint64_t pos,void*buf,size_t len){
 uint8_t*b=(uint8_t*)buf; size_t done=0;
 while(done<len){
  ssize_t n=pread(g_isoFd,b+done,len-done,(off_t)(pos+done));
  if(n<0){if(errno==EINTR)continue;return NO;}
  if(n==0)return NO;
  done+=(size_t)n;}
 return YES;}
static NSData* ReadDirData(uint32_t sector,uint32_t size){
 if(size==0||size>64*1024*1024){SetInstallError(@"โครงสร้างไฟล์ ISO ผิดปกติ");return nil;}
 uint64_t pos=g_base+(uint64_t)sector*2048;
 if(pos+size>g_isoSize){SetInstallError(@"ไฟล์ ISO ไม่ครบหรือเสียหาย");return nil;}
 NSMutableData*dir=[NSMutableData dataWithLength:size];
 if(!ReadExactAt(pos,dir.mutableBytes,size)){
  SetInstallError([NSString stringWithFormat:@"อ่าน ISO ไม่ได้ (%s)",strerror(errno)]);
  return nil;}
 return dir;}
// Build 45: iterative XDVDFS directory walk with an explicit heap
// stack + visited set. The old recursive BST walk (left+right+subdir)
// could overflow the C stack on a degenerate tree from a repacked
// 30 GB disc, and its @autoreleasepool wrapped the whole subtree so
// autoreleased objects accumulated until the root entry returned
// (jetsam). Entries are collected first, then processed one by one,
// each in its own pool. Folder recursion is depth-capped at 32.
static NSArray* CollectDirEntries(NSData*dir){
 NSMutableArray*entries=[NSMutableArray array];
 NSMutableArray*stack=[NSMutableArray arrayWithObject:@0];
 NSMutableSet*visited=[NSMutableSet set];
 while(stack.count){
  NSNumber*offNum=stack.lastObject; [stack removeLastObject];
  NSUInteger off=offNum.unsignedIntegerValue;
  if([visited containsObject:offNum])continue;
  [visited addObject:offNum];
  if(off+14>dir.length)continue;
  uint16_t left,right; [dir getBytes:&left range:NSMakeRange(off,2)];
  [dir getBytes:&right range:NSMakeRange(off+2,2)];
  if(left==0xFFFF&&right==0xFFFF)continue;
  if(right&&(NSUInteger)right*4!=off){
   if((NSUInteger)right*4+14>dir.length){
    SetInstallError(@"โครงสร้างโฟลเดอร์ใน ISO เสียหาย");return nil;}
   [stack addObject:@((NSUInteger)right*4)];}
  if(left&&(NSUInteger)left*4!=off){
   if((NSUInteger)left*4+14>dir.length){
    SetInstallError(@"โครงสร้างโฟลเดอร์ใน ISO เสียหาย");return nil;}
   [stack addObject:@((NSUInteger)left*4)];}
  uint32_t sec=Rd32(dir,off+4), sz=Rd32(dir,off+8);
  uint8_t attr,nlen; [dir getBytes:&attr range:NSMakeRange(off+12,1)];
  [dir getBytes:&nlen range:NSMakeRange(off+13,1)];
  if(nlen==0||off+14+nlen>dir.length)continue;
  NSData*nameData=[dir subdataWithRange:NSMakeRange(off+14,nlen)];
  NSString*name=[[NSString alloc]initWithData:nameData encoding:NSUTF8StringEncoding];
  if(!name)name=[[NSString alloc]initWithData:nameData encoding:NSISOLatin1StringEncoding];
  if(!name.length||[name isEqualToString:@"."]||[name isEqualToString:@".."]||
     [name rangeOfString:@"/"].location!=NSNotFound){[name release];continue;}
  [entries addObject:@{@"name":name,@"sector":@(sec),@"size":@(sz),
   @"isDir":@((attr&0x10)!=0)}];
  [name release];}
 return entries;}
static BOOL ScanDir(uint32_t sector,uint32_t size,int depth){
 if(depth>32){SetInstallError(@"โครงสร้าง ISO ลึกผิดปกติ");return NO;}
 NSData*dir=ReadDirData(sector,size);
 if(!dir)return NO;
 if(dir.length<14)return YES;
 NSArray*entries=CollectDirEntries(dir);
 if(!entries)return NO;
 for(NSDictionary*e in entries){
  @autoreleasepool{
   uint32_t sec=[e[@"sector"] unsignedIntValue];
   uint32_t sz=[e[@"size"] unsignedIntValue];
   if([e[@"isDir"] boolValue]){
    if(sz&&!ScanDir(sec,sz,depth+1))return NO;}
   else{
    uint64_t pos=g_base+(uint64_t)sec*2048;
    if(pos+sz>g_isoSize){
     LogLine([NSString stringWithFormat:
      @"install: scan entry past EOF name=%@ sector=%u size=%u isoSize=%llu",
      e[@"name"],sec,sz,g_isoSize]);
     SetInstallError([NSString stringWithFormat:@"ไฟล์ %@ ใน ISO ไม่ครบ",e[@"name"]]);
     return NO;}
    g_scanFiles++; g_scanBytes+=sz;}}}
 return YES;}
static BOOL ExtractDir(uint32_t sector,uint32_t size,NSString*dest,int depth){
 if(depth>32){SetInstallError(@"โครงสร้าง ISO ลึกผิดปกติ แตกไฟล์ไม่ครบ");return NO;}
 NSData*dir=ReadDirData(sector,size);
 if(!dir)return NO;
 if(dir.length<14)return YES;
 NSArray*entries=CollectDirEntries(dir);
 if(!entries)return NO;
 NSFileManager*fm=NSFileManager.defaultManager;
 [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
 uint8_t*buf=(uint8_t*)malloc(1024*1024);
 if(!buf){SetInstallError(@"หน่วยความจำไม่พอแตกไฟล์เกม");return NO;}
 BOOL okAll=YES;
 for(NSDictionary*e in entries){
  @autoreleasepool{
   NSString*name=e[@"name"];
   uint32_t sec=[e[@"sector"] unsignedIntValue];
   uint32_t sz=[e[@"size"] unsignedIntValue];
   NSString*path=[dest stringByAppendingPathComponent:name];
   if([e[@"isDir"] boolValue]){
    if(sz&&!ExtractDir(sec,sz,path,depth+1)){okAll=NO;break;}}
   else{
    uint64_t pos=g_base+(uint64_t)sec*2048;
    if(pos+sz>g_isoSize){
     SetInstallError([NSString stringWithFormat:@"ไฟล์ %@ ใน ISO ไม่ครบ",name]);
     okAll=NO;break;}
    int out=open(path.fileSystemRepresentation,O_WRONLY|O_CREAT|O_TRUNC,0644);
    if(out<0){
     SetInstallError([NSString stringWithFormat:
      @"สร้างไฟล์ %@ ไม่ได้ (%s) พื้นที่อาจเต็ม",name,strerror(errno)]);
     okAll=NO;break;}
    uint32_t remain=sz; uint64_t at=pos; BOOL ok=YES;
    while(remain){
     size_t chunk=remain>1024*1024?1024*1024:remain;
     if(!ReadExactAt(at,buf,chunk)){ok=NO;break;}
     size_t wrote=0;
     while(wrote<chunk){
      ssize_t n=write(out,buf+wrote,chunk-wrote);
      if(n<0){if(errno==EINTR)continue;ok=NO;break;}
      wrote+=(size_t)n;}
     if(!ok)break;
     at+=chunk; remain-=(uint32_t)chunk;}
    if(close(out)!=0&&ok)ok=NO;
    if(!ok){
     SetInstallError([NSString stringWithFormat:
      @"เขียนไฟล์ %@ ไม่ได้ (%s) พื้นที่เครื่องอาจเต็ม",name,strerror(errno)]);
     okAll=NO;break;}
    g_files++; g_extractDone+=sz;
    if(g_files<=20||g_files%500==0)
     LogLine([NSString stringWithFormat:
      @"extract progress: %ld files, %llu/%llu bytes, free=%llu, last=%@",
      g_files,g_extractDone,g_scanBytes,FreeSpaceBytes(),name]);
    if(g_scanBytes&&g_installProgress){
     int pct=(int)(g_extractDone*100/g_scanBytes);
     if(pct!=g_extractPct){g_extractPct=pct;
      void (^cb)(float)=Block_copy(g_installProgress);
      float frac=(float)pct/100.0f;
      dispatch_async(dispatch_get_main_queue(),^{cb(frac);});
      Block_release(cb);}}
    if(g_files%500==0&&FreeSpaceBytes()<256ULL*1024*1024){
     SetInstallError(@"พื้นที่เครื่องเต็มระหว่างแตกไฟล์เกม เคลียร์พื้นที่แล้วกดเล่นอีกครั้ง");
     okAll=NO;break;}}}}
 free(buf);
 return okAll;}
static BOOL InstallGame(NSString*isoPath,NSString*assets){
 SetInstallError(nil);
 LogLine([NSString stringWithFormat:@"install: start iso=%@",isoPath]);
 NSFileManager*fm=NSFileManager.defaultManager;
 g_isoSize=[fm attributesOfItemAtPath:isoPath error:nil].fileSize;
 LogLine([NSString stringWithFormat:@"install: iso size=%llu bytes free=%llu",
  g_isoSize,FreeSpaceBytes()]);
 if(g_isoSize<100*1024*1024){SetInstallError(@"ไฟล์ ISO เล็กผิดปกติ อาจไม่ใช่ไฟล์เกม");return NO;}
 g_isoFd=open(isoPath.fileSystemRepresentation,O_RDONLY);
 if(g_isoFd<0){SetInstallError(@"เปิดไฟล์ ISO ไม่ได้");return NO;}
 uint64_t bases[]={0xFD90000,0,0x2080000,0x18300000};
 for(int i=0;i<4;i++){
  if(bases[i]+33ULL*2048>g_isoSize)continue;
  uint8_t h[2048];
  if(!ReadExactAt(bases[i]+32*2048,h,sizeof(h)))continue;
  if(memcmp(h,"MICROSOFT*XBOX*MEDIA",20)!=0)continue;
  g_base=bases[i]; g_files=0; g_scanFiles=0; g_scanBytes=0;
  g_extractDone=0; g_extractPct=-1;
  uint32_t rootSec,rootSize;
  memcpy(&rootSec,h+20,4); memcpy(&rootSize,h+24,4);
  LogLine([NSString stringWithFormat:
   @"install: XDVDFS header base=0x%llx root sector=%u size=%u, scanning",
   g_base,rootSec,rootSize]);
  if(!ScanDir(rootSec,rootSize,0)){
   close(g_isoFd);g_isoFd=-1;
   LogLine([NSString stringWithFormat:@"install: scan failed: %@",g_installError]);
   return NO;}
  unsigned long long existing=DirSizeBytes(assets);
  unsigned long long growth=g_scanBytes>existing?g_scanBytes-existing:0;
  unsigned long long need=growth+512ULL*1024*1024;
  unsigned long long freeSpace=FreeSpaceBytes();
  LogLine([NSString stringWithFormat:
   @"install: scan files=%ld extracted=%llu existingAssets=%llu needFree=%llu free=%llu",
   g_scanFiles,g_scanBytes,existing,need,freeSpace]);
  if(freeSpace<need){
   close(g_isoFd);g_isoFd=-1;
   SetInstallError([NSString stringWithFormat:
    @"พื้นที่เครื่องไม่พอแตกไฟล์เกม\nเกมนี้แตกแล้วใช้ %.1f GB\nเครื่องเหลือ %.1f GB ต้องเคลียร์อีก %.1f GB แล้วกดเล่นอีกครั้ง",
    g_scanBytes/1073741824.0,freeSpace/1073741824.0,
    (need-freeSpace)/1073741824.0]);
   LogLine([NSString stringWithFormat:@"install: refused, %@",g_installError]);
   return NO;}
  [fm createDirectoryAtPath:assets withIntermediateDirectories:YES attributes:nil error:nil];
  LogLine(@"install: extracting");
  BOOL ok=ExtractDir(rootSec,rootSize,assets,0);
  close(g_isoFd);g_isoFd=-1;
  NSString*xex=[assets stringByAppendingPathComponent:@"default.xex"];
  unsigned long long xexSize=[fm attributesOfItemAtPath:xex error:nil].fileSize;
  LogLine([NSString stringWithFormat:
   @"install: extract done ok=%d files=%ld default.xex=%llu bytes error=%@",
   ok,g_files,xexSize,g_installError?:@"(none)"]);
  if(!ok)return NO;
  if(xexSize<1024*1024){SetInstallError(@"แตกไฟล์แล้วไม่พบ default.xex ไฟล์ ISO อาจไม่ใช่เกมนี้");return NO;}
  if(g_files<100||g_files!=g_scanFiles){
   SetInstallError([NSString stringWithFormat:
    @"แตกไฟล์ไม่ครบ (%ld จาก %ld ไฟล์) พื้นที่อาจเต็มหรือไฟล์ ISO เสียหาย",
    g_files,g_scanFiles]);return NO;}
  if(![fm fileExistsAtPath:[assets stringByAppendingPathComponent:@"DAT/ytx/EN"]]){
   SetInstallError(@"แตกไฟล์แล้วไม่พบข้อมูลเกม DAT ไฟล์ ISO อาจไม่ใช่เกมนี้");return NO;}
  NSString*marker=[assets stringByAppendingPathComponent:@".ufc3-installed"];
  [[NSString stringWithFormat:@"files=%ld\nisoSize=%llu\nextracted=%llu\n",
    g_files,g_isoSize,g_scanBytes]
   writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
  LogLine(@"install: marker written, install complete");
  return YES;}
 close(g_isoFd);g_isoFd=-1;
 SetInstallError(@"ไม่พบโครงสร้างเกม Xbox 360 ในไฟล์ ISO นี้");
 LogLine(@"install: no XDVDFS header found");
 return NO;}
// === Build 41 mod manager ===
// Layout in Documents/mods:
//   mods/DAT/...            legacy single mod (Thai pack), applied first
//   mods/<ModName>/DAT/...  named mod; later mods override earlier ones
//   mods/<ModName>/ytx/...  DAT-content layout (mapped under DAT/)
//   mods/<ModName>/<file>   single-file mod (destination inferred when
//                           the file name matches exactly one game file)
//   mods/<name>.zip         pending zip, extracted on Play or via the
//                           import button in the Mods tab
// Every Play: restore the previously applied set from pristine backups
// (Documents/mod-backups, captured from the ISO when available so a
// legacy overlay from older builds cannot poison the baseline), then
// apply enabled mods in order. Disabling a mod therefore really
// reverts its files. State lives in Documents/mod-state.json.
static NSString* ModsDir(void){return [Docs() stringByAppendingPathComponent:@"mods"];}
static NSString* ModBackupsDir(void){return [Docs() stringByAppendingPathComponent:@"mod-backups"];}
static NSString* ModStatePath(void){return [Docs() stringByAppendingPathComponent:@"mod-state.json"];}
static NSString* const kLegacyModKey=@"__legacy__";
static NSDictionary* ModPrefs(NSString*key){
 NSDictionary*d=[NSUserDefaults.standardUserDefaults dictionaryForKey:key];
 return d?:@{};}
static BOOL ModIsEnabled(NSString*key){
 NSNumber*v=ModPrefs(@"ufc41_mod_enabled")[key];
 return v?v.boolValue:YES;}
static void ModSetEnabled(NSString*key,BOOL on){
 NSMutableDictionary*d=[ModPrefs(@"ufc41_mod_enabled") mutableCopy];
 d[key]=@(on);
 [NSUserDefaults.standardUserDefaults setObject:d forKey:@"ufc41_mod_enabled"];
 [NSUserDefaults.standardUserDefaults synchronize];}
static long ModOrderValue(NSString*key){
 NSNumber*v=ModPrefs(@"ufc41_mod_order")[key];
 return v?v.longValue:100000;}
static NSSet* KnownDATSubdirs(void){
 static NSSet*s=nil;
 if(!s)s=[NSSet setWithArray:@[@"ai",@"audience",@"bik",@"caf",@"careermode",
  @"chara",@"eff",@"event",@"fonts",@"giwy",@"hud",@"menu",@"modecommon",
  @"motion",@"mov",@"object",@"online",@"paint",@"pausemenu",@"pms",
  @"progress",@"shader",@"shop",@"sound",@"stage",@"theme",@"tutorial",
  @"viewer",@"ytx"]];
 return s;}
static BOOL IsLanguageDir(NSString*name){
 return [@[@"en",@"de",@"es",@"fr",@"it",@"pt"] containsObject:name.lowercaseString];}
static BOOL IsArchiveName(NSString*name){
 NSString*low=name.lowercaseString;
 return [low hasSuffix:@".zip"]||[low hasSuffix:@".rar"]||[low hasSuffix:@".7z"];}
static BOOL IsSkippedModFile(NSString*rel){
 NSString*base=rel.lastPathComponent.lowercaseString;
 return [base isEqualToString:@".ds_store"]||[base isEqualToString:@"ufc3.env"]||
  [base isEqualToString:@"mod.json"]||[base hasPrefix:@"readme"]||
  [base isEqualToString:@"thumbs.db"]||[rel hasPrefix:@"__MACOSX/"];}
static NSString* HumanSize(unsigned long long n){
 if(n>=1024ULL*1024*1024)return [NSString stringWithFormat:@"%.2f GB",n/1073741824.0];
 if(n>=1024*1024)return [NSString stringWithFormat:@"%.1f MB",n/1048576.0];
 if(n>=1024)return [NSString stringWithFormat:@"%.0f KB",n/1024.0];
 return [NSString stringWithFormat:@"%llu B",n];}
// Resolve a mod folder to the folder whose contents map onto the game.
// mappingPrefix is prepended to every relative path ("" or "DAT/" or
// "DAT/ytx/"). Returns nil and sets reason when the structure cannot be
// a UFC Undisputed 3 (Xbox 360) mod.
static NSString* ResolveModRoot(NSString*path,NSString**mappingPrefix,NSString**reason,int depth){
 NSFileManager*fm=NSFileManager.defaultManager;
 *mappingPrefix=@"";
 if(depth>3){*reason=@"โฟลเดอร์ซ้อนลึกเกินไป";return nil;}
 NSArray*entries=[fm contentsOfDirectoryAtPath:path error:nil];
 if(!entries.count){*reason=@"โฟลเดอร์ว่าง";return nil;}
 NSMutableArray*dirs=[NSMutableArray array];
 BOOL hasFile=NO;
 for(NSString*e in entries){
  if([e isEqualToString:@"__MACOSX"]||[e hasPrefix:@"."])continue;
  BOOL isDir=NO;
  if(![fm fileExistsAtPath:[path stringByAppendingPathComponent:e] isDirectory:&isDir])continue;
  if(isDir)[dirs addObject:e];else hasFile=YES;}
 for(NSString*d in dirs)
  if([d.lowercaseString isEqualToString:@"dat"])return path;
 for(NSString*d in dirs)
  if([KnownDATSubdirs() containsObject:d.lowercaseString]){
   *mappingPrefix=@"DAT/";return path;}
 for(NSString*d in dirs)
  if(IsLanguageDir(d)){*mappingPrefix=@"DAT/ytx/";return path;}
 // Top-level game files (AvatarAssetPack, nxeart) or loose single files.
 if(hasFile)return path;
 // One wrapper folder (mods/, <ModName>/, data/) around the real mod.
 if(dirs.count==1)
  return ResolveModRoot([path stringByAppendingPathComponent:dirs[0]],
                        mappingPrefix,reason,depth+1);
 *reason=@"ไม่พบโครงสร้าง DAT ของเกมนี้";
 return nil;}
static NSArray* EnumerateFiles(NSString*root){
 NSMutableArray*out=[NSMutableArray array];
 NSFileManager*fm=NSFileManager.defaultManager;
 for(NSString*rel in [fm enumeratorAtPath:root]){
  NSString*full=[root stringByAppendingPathComponent:rel];
  NSDictionary*attrs=[fm attributesOfItemAtPath:full error:nil];
  if([attrs.fileType isEqualToString:NSFileTypeRegular])[out addObject:rel];}
 [out sortUsingSelector:@selector(localizedStandardCompare:)];
 return out;}
// Files belonging to the legacy root mod: DAT tree, DAT-content folders,
// language folders and loose files. Named mod folders and archives in
// the same directory are separate mods, not part of the legacy mod.
static NSArray* LegacyModFiles(NSString*mods){
 NSMutableArray*out=[NSMutableArray array];
 NSFileManager*fm=NSFileManager.defaultManager;
 for(NSString*rel in [fm enumeratorAtPath:mods]){
  NSString*first=[rel componentsSeparatedByString:@"/"].firstObject;
  NSString*firstLow=first.lowercaseString;
  BOOL legacyDir=[firstLow isEqualToString:@"dat"]||
   [KnownDATSubdirs() containsObject:firstLow]||IsLanguageDir(first);
  BOOL isDir=NO;
  NSString*full=[mods stringByAppendingPathComponent:rel];
  if(![fm fileExistsAtPath:full isDirectory:&isDir])continue;
  if(isDir)continue;
  if(!legacyDir&&[rel rangeOfString:@"/"].location!=NSNotFound)continue;
  if(IsArchiveName(rel))continue;
  NSDictionary*attrs=[fm attributesOfItemAtPath:full error:nil];
  if([attrs.fileType isEqualToString:NSFileTypeRegular])[out addObject:rel];}
 [out sortUsingSelector:@selector(localizedStandardCompare:)];
 return out;}
static NSString* LegacyMappingPrefix(NSString*mods){
 NSFileManager*fm=NSFileManager.defaultManager;
 for(NSString*e in [fm contentsOfDirectoryAtPath:mods error:nil]){
  BOOL isDir=NO;
  if(![fm fileExistsAtPath:[mods stringByAppendingPathComponent:e] isDirectory:&isDir]||!isDir)continue;
  if([e.lowercaseString isEqualToString:@"dat"])return @"";
  if([KnownDATSubdirs() containsObject:e.lowercaseString])return @"DAT/";
  if(IsLanguageDir(e))return @"DAT/ytx/";}
 return @"";}
static NSDictionary* ReadModJSON(NSString*root){
 for(NSString*cand in @[root,root.stringByDeletingLastPathComponent]){
  NSString*p=[cand stringByAppendingPathComponent:@"mod.json"];
  NSData*data=[NSData dataWithContentsOfFile:p];
  if(!data)continue;
  id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if([obj isKindOfClass:NSDictionary.class])return obj;}
 return nil;}
static NSMutableDictionary* MakeModDict(NSString*key,NSString*name,NSString*path,
                                        NSString*kind){
 NSMutableDictionary*m=[NSMutableDictionary dictionary];
 m[@"key"]=key;m[@"name"]=name;m[@"path"]=path;m[@"kind"]=kind;
 m[@"enabled"]=@(ModIsEnabled(key));
 m[@"order"]=@(ModOrderValue(key));
 m[@"valid"]=@YES;m[@"reason"]=@"";m[@"files"]=@0;m[@"size"]=@0;
 return m;}
static void FillModStats(NSMutableDictionary*m,NSArray*files,NSString*root){
 unsigned long long total=0;
 NSFileManager*fm=NSFileManager.defaultManager;
 for(NSString*rel in files)
  total+=[fm attributesOfItemAtPath:[root stringByAppendingPathComponent:rel]
                              error:nil].fileSize;
 m[@"files"]=@(files.count);m[@"size"]=@(total);}
static NSArray* DiscoverMods(void){
 NSFileManager*fm=NSFileManager.defaultManager;
 NSString*mods=ModsDir();
 [fm createDirectoryAtPath:mods withIntermediateDirectories:YES attributes:nil error:nil];
 NSMutableArray*out=[NSMutableArray array];
 NSArray*legacyFiles=LegacyModFiles(mods);
 NSMutableArray*usableLegacy=[NSMutableArray array];
 for(NSString*rel in legacyFiles)if(!IsSkippedModFile(rel))[usableLegacy addObject:rel];
 if(usableLegacy.count){
  NSMutableDictionary*m=MakeModDict(kLegacyModKey,@"มอดหลัก (โฟลเดอร์ mods)",mods,@"legacy");
  m[@"root"]=mods;m[@"prefix"]=LegacyMappingPrefix(mods);
  FillModStats(m,usableLegacy,mods);
  [out addObject:m];}
 NSMutableSet*folderNames=[NSMutableSet set];
 for(NSString*e in [fm contentsOfDirectoryAtPath:mods error:nil]){
  BOOL d=NO;
  if([fm fileExistsAtPath:[mods stringByAppendingPathComponent:e] isDirectory:&d]&&d)
   [folderNames addObject:e];}
 for(NSString*e in [fm contentsOfDirectoryAtPath:mods error:nil]){
  NSString*full=[mods stringByAppendingPathComponent:e];
  BOOL isDir=NO;
  if(![fm fileExistsAtPath:full isDirectory:&isDir])continue;
  NSString*low=e.lowercaseString;
  if(isDir){
   if([low isEqualToString:@"dat"]||[KnownDATSubdirs() containsObject:low]||
      IsLanguageDir(e)||[e hasPrefix:@"."]||[e isEqualToString:@"__MACOSX"])continue;
   NSMutableDictionary*m=MakeModDict(e,e,full,@"folder");
   NSString*prefix=nil,*reason=nil;
   NSString*root=ResolveModRoot(full,&prefix,&reason,0);
   if(root){
    m[@"root"]=root;m[@"prefix"]=prefix;
    NSMutableArray*files=[NSMutableArray array];
    for(NSString*rel in EnumerateFiles(root))
     if(!IsSkippedModFile(rel)&&!IsArchiveName(rel))[files addObject:rel];
    FillModStats(m,files,root);
    NSDictionary*meta=ReadModJSON(root);
    if(meta){
     NSMutableArray*bits=[NSMutableArray array];
     if([meta[@"name"] isKindOfClass:NSString.class])[bits addObject:meta[@"name"]];
     if([meta[@"version"] isKindOfClass:NSString.class])
      [bits addObject:[NSString stringWithFormat:@"v%@",meta[@"version"]]];
     if([meta[@"author"] isKindOfClass:NSString.class])
      [bits addObject:[NSString stringWithFormat:@"โดย %@",meta[@"author"]]];
     if(bits.count)m[@"meta"]=[bits componentsJoinedByString:@" • "];}
    if(!files.count){m[@"valid"]=@NO;m[@"reason"]=@"ไม่มีไฟล์ที่ใช้ได้ในมอด";}}
   else{m[@"valid"]=@NO;m[@"reason"]=reason?:@"โครงสร้างมอดไม่ถูกต้อง";}
   [out addObject:m];}
  else if([low hasSuffix:@".zip"]){
   NSString*base=[e stringByDeletingPathExtension];
   // Already extracted to a folder of the same name: the folder entry
   // represents this mod, do not list the zip twice.
   if([folderNames containsObject:base])continue;
   NSMutableDictionary*m=MakeModDict(base,base,full,@"zip");
   m[@"reason"]=@"ไฟล์ zip จะแตกให้เองตอนกดเล่น";
   m[@"size"]=@([fm attributesOfItemAtPath:full error:nil].fileSize);
   [out addObject:m];}
  else if([low hasSuffix:@".rar"]||[low hasSuffix:@".7z"]){
   NSMutableDictionary*m=MakeModDict(e,e,full,@"unsupported");
   m[@"valid"]=@NO;
   m[@"reason"]=[NSString stringWithFormat:@"ไฟล์ %@ แตกในแอปไม่ได้ ให้แตกเป็นโฟลเดอร์หรือ zip ก่อน",
    low.pathExtension.uppercaseString];
   [out addObject:m];}}
 [out sortUsingComparator:^NSComparisonResult(NSDictionary*a,NSDictionary*b){
  BOOL aLegacy=[a[@"kind"] isEqualToString:@"legacy"];
  BOOL bLegacy=[b[@"kind"] isEqualToString:@"legacy"];
  if(aLegacy!=bLegacy)return aLegacy?NSOrderedAscending:NSOrderedDescending;
  long oa=[a[@"order"] longValue],ob=[b[@"order"] longValue];
  if(oa!=ob)return oa<ob?NSOrderedAscending:NSOrderedDescending;
  return [a[@"name"] localizedStandardCompare:b[@"name"]];}];
 return out;}
static NSString* ModsInfo(void){
 NSArray*mods=DiscoverMods();
 long on=0;
 for(NSDictionary*m in mods)if([m[@"enabled"] boolValue]&&[m[@"valid"] boolValue])on++;
 return [NSString stringWithFormat:@"เปิด %ld/%lu มอด",on,(unsigned long)mods.count];}

// --- ZIP extraction (own reader, see UFC41 core above) ---
typedef struct{NSFileHandle*handle;uint64_t remain;}ZipReadCtx;
static int ZipRead(void*ctx,uint8_t*buf,size_t cap,size_t*outLen){
 ZipReadCtx*c=(ZipReadCtx*)ctx;
 *outLen=0;
 if(c->remain==0)return 1;
 NSUInteger want=(NSUInteger)MIN((uint64_t)cap,c->remain);
 @try{
  NSData*d=[c->handle readDataOfLength:want];
  if(d.length==0)return 0;
  memcpy(buf,d.bytes,d.length);
  *outLen=d.length;c->remain-=d.length;
  return 1;
 }@catch(NSException*e){return 0;}}
typedef struct{NSFileHandle*handle;uint32_t crc;uint64_t total;}ZipWriteCtx;
static int ZipWrite(void*ctx,const uint8_t*buf,size_t len){
 ZipWriteCtx*c=(ZipWriteCtx*)ctx;
 c->crc=UFC41CRC32Update(c->crc,buf,len);
 c->total+=len;
 @try{
  [c->handle writeData:[NSData dataWithBytesNoCopy:(void*)buf length:len freeWhenDone:NO]];
  return 1;
 }@catch(NSException*e){return 0;}}
typedef struct{NSMutableArray*entries;int failed;}ZipCollectCtx;
static int ZipCollect(void*ctx,const UFC41ZipEntry*e){
 ZipCollectCtx*c=(ZipCollectCtx*)ctx;
 NSData*nameData=[NSData dataWithBytes:e->name length:e->nameLen];
 NSString*name=[[NSString alloc]initWithData:nameData encoding:NSUTF8StringEncoding];
 if(!name)name=[[NSString alloc]initWithData:nameData encoding:NSISOLatin1StringEncoding];
 if(!name){c->failed=1;return 0;}
 [c->entries addObject:@{@"name":name,@"flags":@(e->flags),@"method":@(e->method),
  @"crc":@(e->crc),@"comp":@(e->compSize),@"uncomp":@(e->uncompSize),
  @"offset":@(e->localOffset),@"extAttrs":@(e->externalAttrs)}];
 return 1;}
// Extract a zip into destDir (created fresh). Rejects encrypted entries,
// unsupported methods, path traversal, symlinks and zip bombs with a
// Thai error message. progress may be nil.
static BOOL ExtractZip(NSString*zipPath,NSString*destDir,NSString**err,
                       void(^progress)(long done,long total,NSString*name)){
 NSFileManager*fm=NSFileManager.defaultManager;
 NSFileHandle*h=[NSFileHandle fileHandleForReadingAtPath:zipPath];
 if(!h){*err=@"เปิดไฟล์ zip ไม่ได้";return NO;}
 unsigned long long fileSize=[fm attributesOfItemAtPath:zipPath error:nil].fileSize;
 if(fileSize<22){*err=@"ไฟล์ zip เล็กผิดปกติหรือเสียหาย";[h closeFile];return NO;}
 NSUInteger tailLen=(NSUInteger)MIN(fileSize,70000ULL);
 NSData*tail=nil;
 @try{
  [h seekToFileOffset:fileSize-tailLen];
  tail=[h readDataOfLength:tailLen];
 }@catch(NSException*e){}
 if(tail.length<22){*err=@"อ่านไฟล์ zip ไม่ได้";[h closeFile];return NO;}
 uint64_t entries=0,cdSize=0,cdOffset=0,recPos=0;int need64=0;
 long at=UFC41ZipFindEOCD((const uint8_t*)tail.bytes,tail.length,fileSize,
                          &entries,&cdSize,&cdOffset,&need64,&recPos);
 if(at<0){*err=@"ไฟล์นี้ไม่ใช่ zip ที่สมบูรณ์ (ไม่พบสารบัญไฟล์)";[h closeFile];return NO;}
 if(need64){
  NSData*rec=nil;
  @try{[h seekToFileOffset:recPos];rec=[h readDataOfLength:56];}@catch(NSException*e){}
  if(rec.length<56||!UFC41ZipParse64Record((const uint8_t*)rec.bytes,rec.length,&entries,&cdSize,&cdOffset)){
   *err=@"ไฟล์ zip64 เสียหาย";[h closeFile];return NO;}}
 if(entries>20000){*err=@"ไฟล์ zip มีไฟล์มากผิดปกติ (เกิน 20,000 ไฟล์)";[h closeFile];return NO;}
 if(cdSize>64ULL*1024*1024||cdOffset+cdSize>fileSize){
  *err=@"สารบัญไฟล์ zip ผิดปกติ";[h closeFile];return NO;}
 NSData*cd=nil;
 @try{[h seekToFileOffset:cdOffset];cd=[h readDataOfLength:(NSUInteger)cdSize];}
 @catch(NSException*e){}
 if(cd.length<cdSize){*err=@"อ่านสารบัญไฟล์ zip ไม่ครบ";[h closeFile];return NO;}
 NSMutableArray*list=[NSMutableArray array];
 ZipCollectCtx collect;collect.entries=list;collect.failed=0;
 if(!UFC41ZipParseCD((const uint8_t*)cd.bytes,cd.length,ZipCollect,&collect)||collect.failed){
  *err=@"สารบัญไฟล์ zip เสียหาย";[h closeFile];return NO;}
 unsigned long long totalUncomp=0;
 for(NSDictionary*e in list){
  totalUncomp+=[e[@"uncomp"] unsignedLongLongValue];
  if([e[@"uncomp"] unsignedLongLongValue]>2ULL*1024*1024*1024){
   *err=[NSString stringWithFormat:@"ไฟล์ %@ ใน zip ใหญ่เกิน 2 GB",e[@"name"]];
   [h closeFile];return NO;}
  unsigned long long comp=[e[@"comp"] unsignedLongLongValue];
  unsigned long long uncomp=[e[@"uncomp"] unsignedLongLongValue];
  if(comp>0&&uncomp>100ULL*1024*1024&&uncomp/comp>200){
   *err=@"ไฟล์ zip ขยายตัวผิดปกติ อาจเป็นไฟล์อันตราย";[h closeFile];return NO;}}
 if(totalUncomp>4ULL*1024*1024*1024){
  *err=@"มอดใน zip ขยายแล้วใหญ่เกิน 4 GB";[h closeFile];return NO;}
 NSDictionary*fs=[fm attributesOfFileSystemForPath:Docs() error:nil];
 unsigned long long freeSpace=[fs[NSFileSystemFreeSize] unsignedLongLongValue];
 if(freeSpace<totalUncomp+256ULL*1024*1024){
  *err=[NSString stringWithFormat:@"พื้นที่เครื่องเหลือ %@ ต้องว่างอย่างน้อย %@ สำหรับแตกมอด",
   HumanSize(freeSpace),HumanSize(totalUncomp+256ULL*1024*1024)];
  [h closeFile];return NO;}
 [fm removeItemAtPath:destDir error:nil];
 [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];
 long done=0;
 for(NSDictionary*e in list){
  @autoreleasepool{
  done++;
  NSString*name=[e[@"name"] stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
  if(progress)progress(done,(long)list.count,name);
  if([name hasPrefix:@"__MACOSX/"]||[name.lastPathComponent isEqualToString:@".DS_Store"])
   continue;
  if([name hasSuffix:@"/"])continue;
  // Path traversal / absolute paths must never escape the mod folder.
  BOOL badPath=[name hasPrefix:@"/"]||[name rangeOfString:@":"].location==1;
  for(NSString*comp in [name componentsSeparatedByString:@"/"])
   if([comp isEqualToString:@".."]||[comp isEqualToString:@"."])badPath=YES;
  if(badPath||!name.length){
   *err=[NSString stringWithFormat:@"ไฟล์ zip มีเส้นทางไม่ปลอดภัย: %@",name];
   [h closeFile];[fm removeItemAtPath:destDir error:nil];return NO;}
  if([e[@"flags"] intValue]&1){
   *err=@"ไฟล์ zip นี้มีรหัสผ่าน แตกในแอปไม่ได้";[h closeFile];
   [fm removeItemAtPath:destDir error:nil];return NO;}
  uint32_t extAttrs=[e[@"extAttrs"] unsignedIntValue];
  if(((extAttrs>>16)&0xF000)==0xA000){
   *err=[NSString stringWithFormat:@"ไฟล์ zip มีลิงก์ไม่ปลอดภัย: %@",name];
   [h closeFile];[fm removeItemAtPath:destDir error:nil];return NO;}
  int method=[e[@"method"] intValue];
  if(method!=0&&method!=8){
   *err=[NSString stringWithFormat:@"ไฟล์ zip ใช้วิธีบีบอัดแบบ %d ที่แอปยังแตกไม่ได้ ให้แตกแล้วบีบเป็น zip ธรรมดาก่อน",method];
   [h closeFile];[fm removeItemAtPath:destDir error:nil];return NO;}
  unsigned long long localOffset=[e[@"offset"] unsignedLongLongValue];
  NSData*hdr=nil;
  @try{[h seekToFileOffset:localOffset];hdr=[h readDataOfLength:30];}
  @catch(NSException*ex){}
  long dataOff=hdr.length>=30?UFC41ZipLocalDataOffset((const uint8_t*)hdr.bytes,hdr.length):-1;
  if(dataOff<0){
   *err=[NSString stringWithFormat:@"ไฟล์ zip เสียหายที่ %@",name];
   [h closeFile];[fm removeItemAtPath:destDir error:nil];return NO;}
  NSString*dest=[destDir stringByAppendingPathComponent:name];
  [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent
   withIntermediateDirectories:YES attributes:nil error:nil];
  if(![fm createFileAtPath:dest contents:nil attributes:nil]){
   *err=[NSString stringWithFormat:@"สร้างไฟล์ %@ ไม่ได้ พื้นที่อาจเต็ม",name];
   [h closeFile];[fm removeItemAtPath:destDir error:nil];return NO;}
  NSFileHandle*out=[NSFileHandle fileHandleForWritingAtPath:dest];
  if(!out){*err=@"เปิดไฟล์ปลายทางไม่ได้";[h closeFile];
   [fm removeItemAtPath:destDir error:nil];return NO;}
  BOOL ok=NO;uint64_t produced=0;uint32_t crc=0;
  @try{
   [h seekToFileOffset:localOffset+dataOff];
   ZipReadCtx rc;rc.handle=h;rc.remain=[e[@"comp"] unsignedLongLongValue];
   ZipWriteCtx wc;wc.handle=out;wc.crc=0;wc.total=0;
   if(method==8){
    ok=UFC41InflateRaw(ZipRead,&rc,ZipWrite,&wc,&produced)?YES:NO;}
   else{
    ok=YES;uint8_t buf[65536];size_t n=0;
    while(ZipRead(&rc,buf,sizeof(buf),&n)&&n>0)
     if(!ZipWrite(&wc,buf,n)){ok=NO;break;}
    produced=wc.total;}
   crc=wc.crc;
  }@catch(NSException*ex){ok=NO;}
  @try{[out synchronizeFile];[out closeFile];}@catch(NSException*ex){}
  if(!ok||produced!=[e[@"uncomp"] unsignedLongLongValue]||
     crc!=[e[@"crc"] unsignedIntValue]){
   *err=[NSString stringWithFormat:@"แตกไฟล์ %@ ไม่สมบูรณ์ ไฟล์ zip อาจเสียหาย",name];
   [h closeFile];[fm removeItemAtPath:destDir error:nil];return NO;}}}
 [h closeFile];
 LogLine([NSString stringWithFormat:@"zip: extracted %lu entries (%@) from %@",
  (unsigned long)list.count,HumanSize(totalUncomp),zipPath.lastPathComponent]);
 return YES;}
static NSString* UniqueModFolderName(NSString*base){
 NSFileManager*fm=NSFileManager.defaultManager;
 NSString*name=base.length?base:@"มอดใหม่";
 NSString*cand=name;int n=2;
 while([fm fileExistsAtPath:[ModsDir() stringByAppendingPathComponent:cand]])
  cand=[NSString stringWithFormat:@"%@ %d",name,n++];
 return cand;}
// Install a zip as one mod (or several, when the zip holds multiple mod
// folders). Returns installed mod names, or nil with a Thai error.
static NSArray* InstallZipMod(NSString*zipPath,NSString**err,
                              void(^progress)(long,long,NSString*)){
 NSFileManager*fm=NSFileManager.defaultManager;
 NSString*tmp=[ModsDir() stringByAppendingPathComponent:
  [NSString stringWithFormat:@".tmp-import-%@",NSUUID.UUID.UUIDString]];
 NSString*extractErr=nil;
 if(!ExtractZip(zipPath,tmp,&extractErr,progress)){*err=extractErr;return nil;}
 NSString*prefix=nil,*reason=nil;
 NSString*root=ResolveModRoot(tmp,&prefix,&reason,0);
 NSMutableArray*installed=[NSMutableArray array];
 if(root){
  NSString*base=zipPath.lastPathComponent.stringByDeletingPathExtension;
  NSString*name=UniqueModFolderName(base);
  NSError*merr=nil;
  if(![fm moveItemAtPath:tmp toPath:[ModsDir() stringByAppendingPathComponent:name]
                   error:&merr]){
   [fm removeItemAtPath:tmp error:nil];
   *err=[NSString stringWithFormat:@"ติดตั้งมอดไม่ได้: %@",merr.localizedDescription];
   return nil;}
  [installed addObject:name];
  LogLine([NSString stringWithFormat:@"mods: installed zip mod '%@' from %@",
   name,zipPath.lastPathComponent]);
  return installed;}
 // Multiple mod folders inside one zip.
 for(NSString*e in [fm contentsOfDirectoryAtPath:tmp error:nil]){
  NSString*full=[tmp stringByAppendingPathComponent:e];
  BOOL isDir=NO;
  if(![fm fileExistsAtPath:full isDirectory:&isDir]||!isDir)continue;
  NSString*p2=nil,*r2=nil;
  if(!ResolveModRoot(full,&p2,&r2,0))continue;
  NSString*name=UniqueModFolderName(e);
  if([fm moveItemAtPath:full toPath:[ModsDir() stringByAppendingPathComponent:name]
                  error:nil]){
   [installed addObject:name];
   LogLine([NSString stringWithFormat:@"mods: installed zip mod '%@' (multi-mod zip)",name]);}}
 [fm removeItemAtPath:tmp error:nil];
 if(!installed.count){
  *err=[NSString stringWithFormat:@"zip นี้ไม่ใช่โครงสร้างมอดของเกมนี้ (%@) ต้องมีโฟลเดอร์ DAT หรือไฟล์เกมข้างใน",
   reason?:@"ไม่พบ DAT"];
  return nil;}
 return installed;}

// --- Selective original-file extraction from the ISO (XDVDFS) ---
// Used to capture pristine backups even when an older build already
// overlaid mods onto assets/. Returns 1 found+written, 0 not in ISO,
// -1 error. Handle and directory listings are cached: a big mod can
// touch thousands of paths and must not reopen the ISO per file.
static NSFileHandle* g_isoCacheHandle=nil;
static NSString* g_isoCachePath=nil;
static uint64_t g_isoCacheBase=0,g_isoCacheSize=0;
static uint32_t g_isoRootSector=0,g_isoRootSize=0;
static NSMutableDictionary* g_isoDirCache=nil;
static BOOL IsoOpenCached(NSString*isoPath){
 if(!isoPath)return NO;
 if(g_isoCacheHandle&&[g_isoCachePath isEqualToString:isoPath])return YES;
 [g_isoCacheHandle closeFile];[g_isoCacheHandle release];g_isoCacheHandle=nil;
 [g_isoCachePath release];g_isoCachePath=nil;
 [g_isoDirCache release];g_isoDirCache=nil;
 NSFileManager*fm=NSFileManager.defaultManager;
 NSFileHandle*h=[NSFileHandle fileHandleForReadingAtPath:isoPath];
 if(!h)return NO;
 uint64_t isoSize=[fm attributesOfItemAtPath:isoPath error:nil].fileSize;
 uint64_t bases[]={0xFD90000,0,0x2080000,0x18300000};
 for(int i=0;i<4;i++){
  if(bases[i]+33ULL*2048>isoSize)continue;
  NSData*hdr=nil;
  @try{[h seekToFileOffset:bases[i]+32*2048];hdr=[h readDataOfLength:2048];}
  @catch(NSException*e){continue;}
  if(hdr.length>=28&&memcmp(hdr.bytes,"MICROSOFT*XBOX*MEDIA",20)==0){
   g_isoCacheHandle=[h retain];g_isoCachePath=[isoPath retain];
   g_isoCacheBase=bases[i];g_isoCacheSize=isoSize;
   g_isoRootSector=Rd32(hdr,20);g_isoRootSize=Rd32(hdr,24);
   g_isoDirCache=[[NSMutableDictionary dictionary] retain];
   return YES;}}
 [h closeFile];
 return NO;}
static void IsoCollectDir(NSData*dir,NSUInteger off,
                          NSMutableDictionary*out,int depth){
 // Build 45: iterative (was recursive with depth+1 per sibling,
 // which falsely bailed out at depth>64 on large directories).
 NSMutableArray*stack=[NSMutableArray arrayWithObject:@(off)];
 NSMutableSet*visited=[NSMutableSet set];
 while(stack.count){
  NSNumber*offNum=stack.lastObject; [stack removeLastObject];
  NSUInteger o=offNum.unsignedIntegerValue;
  if([visited containsObject:offNum])continue;
  [visited addObject:offNum];
  if(o+14>dir.length)continue;
  uint16_t left,right;
  [dir getBytes:&left range:NSMakeRange(o,2)];
  [dir getBytes:&right range:NSMakeRange(o+2,2)];
  if(left==0xFFFF&&right==0xFFFF)continue;
  if(right&&(NSUInteger)right*4!=o&&
     (NSUInteger)right*4+14<=dir.length)[stack addObject:@((NSUInteger)right*4)];
  if(left&&(NSUInteger)left*4!=o&&
     (NSUInteger)left*4+14<=dir.length)[stack addObject:@((NSUInteger)left*4)];
  uint8_t attr,nlen;
  [dir getBytes:&attr range:NSMakeRange(o+12,1)];
  [dir getBytes:&nlen range:NSMakeRange(o+13,1)];
  if(nlen&&o+14+nlen<=dir.length){
   NSString*entry=[[NSString alloc]initWithData:
    [dir subdataWithRange:NSMakeRange(o+14,nlen)] encoding:NSUTF8StringEncoding];
   if(entry.length)out[entry.lowercaseString]=
    @{@"sector":@(Rd32(dir,o+4)),@"size":@(Rd32(dir,o+8)),
      @"isDir":@((attr&0x10)!=0)};
   [entry release];}}}
static NSDictionary* IsoListDir(uint32_t sector,uint32_t size){
 NSString*key=[NSString stringWithFormat:@"%u:%u",sector,size];
 NSDictionary*cached=g_isoDirCache[key];
 if(cached)return cached;
 NSMutableDictionary*out=[NSMutableDictionary dictionary];
 if(size&&size<=64*1024*1024){
  uint64_t pos=g_isoCacheBase+(uint64_t)sector*2048;
  if(pos+size<=g_isoCacheSize){
   NSData*dir=nil;
   @try{[g_isoCacheHandle seekToFileOffset:pos];
        dir=[g_isoCacheHandle readDataOfLength:size];}
   @catch(NSException*e){}
   if(dir.length>=size)IsoCollectDir(dir,0,out,0);}}
 g_isoDirCache[key]=out;
 return out;}
static int IsoExtractFile(NSString*isoPath,NSString*relPath,NSString*destPath){
 if(!IsoOpenCached(isoPath))return isoPath?-1:0;
 NSFileManager*fm=NSFileManager.defaultManager;
 uint32_t sector=g_isoRootSector,size=g_isoRootSize;
 NSArray*comps=[relPath componentsSeparatedByString:@"/"];
 for(NSUInteger c=0;c<comps.count;c++){
  NSDictionary*entry=IsoListDir(sector,size)[((NSString*)comps[c]).lowercaseString];
  if(!entry)return 0;
  sector=[entry[@"sector"] unsignedIntValue];
  size=[entry[@"size"] unsignedIntValue];
  BOOL isDir=[entry[@"isDir"] boolValue];
  if(c+1<comps.count&&!isDir)return 0;
  if(c+1==comps.count&&isDir)return 0;}
 uint64_t pos=g_isoCacheBase+(uint64_t)sector*2048;
 if(pos+size>g_isoCacheSize)return -1;
 [fm createDirectoryAtPath:destPath.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES attributes:nil error:nil];
 NSString*tmp=[destPath stringByAppendingString:@".ufc3tmp"];
 [fm removeItemAtPath:tmp error:nil];
 if(![fm createFileAtPath:tmp contents:nil attributes:nil])return -1;
 NSFileHandle*out=[NSFileHandle fileHandleForWritingAtPath:tmp];
 if(!out)return -1;
 uint32_t remain=size;BOOL ok=YES;
 @try{
  [g_isoCacheHandle seekToFileOffset:pos];
  while(remain){
   @autoreleasepool{
    NSData*data=[g_isoCacheHandle readDataOfLength:MIN(remain,256*1024)];
    if(data.length==0){ok=NO;break;}
    [out writeData:data];
    remain-=(uint32_t)data.length;}}}
 @catch(NSException*e){ok=NO;}
 @try{[out synchronizeFile];[out closeFile];}@catch(NSException*e){}
 if(ok&&[fm attributesOfItemAtPath:tmp error:nil].fileSize==size){
  [fm removeItemAtPath:destPath error:nil];
  return [fm moveItemAtPath:tmp toPath:destPath error:nil]?1:-1;}
 [fm removeItemAtPath:tmp error:nil];
 return -1;}
// --- Apply / restore ---
static BOOL CopySwapFile(NSString*src,NSString*dst){
 NSFileManager*fm=NSFileManager.defaultManager;
 BOOL isDir=NO;
 if([fm fileExistsAtPath:dst isDirectory:&isDir]&&isDir)return NO;
 [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES attributes:nil error:nil];
 NSString*tmp=[dst stringByAppendingString:@".ufc3tmp"];
 [fm removeItemAtPath:tmp error:nil];
 NSError*err=nil;
 if(![fm copyItemAtPath:src toPath:tmp error:&err])return NO;
 unsigned long long ss=[fm attributesOfItemAtPath:src error:nil].fileSize;
 unsigned long long ts=[fm attributesOfItemAtPath:tmp error:nil].fileSize;
 if(ss!=ts){[fm removeItemAtPath:tmp error:nil];return NO;}
 [fm removeItemAtPath:dst error:nil];
 if(![fm moveItemAtPath:tmp toPath:dst error:&err]){
  [fm removeItemAtPath:tmp error:nil];return NO;}
 return YES;}
static NSDictionary* ReadModState(void){
 NSData*data=[NSData dataWithContentsOfFile:ModStatePath()];
 if(!data)return nil;
 id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
 return [obj isKindOfClass:NSDictionary.class]?obj:nil;}
static void WriteModState(NSDictionary*state){
 NSData*data=[NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
 [data writeToFile:ModStatePath() atomically:YES];}
static BOOL RestorePreviousMods(NSString*assets,NSString*isoPath){
 NSDictionary*state=ReadModState();
 NSArray*applied=state[@"applied"];
 if(![applied isKindOfClass:NSArray.class]||!applied.count)return YES;
 NSFileManager*fm=NSFileManager.defaultManager;
 long restored=0,removed=0,failed=0;
 for(NSDictionary*item in applied.reverseObjectEnumerator){
  @autoreleasepool{
  NSString*rel=item[@"path"];
  if(![rel isKindOfClass:NSString.class])continue;
  NSString*dst=[assets stringByAppendingPathComponent:rel];
  if([item[@"hadOriginal"] boolValue]){
   NSString*backup=[ModBackupsDir() stringByAppendingPathComponent:rel];
   if([fm fileExistsAtPath:backup]){
    if(CopySwapFile(backup,dst))restored++;
    else{failed++;LogLine([NSString stringWithFormat:@"mods: restore failed %@",rel]);}}
   else if(IsoExtractFile(isoPath,rel,dst)==1)restored++;
   else{failed++;
    LogLine([NSString stringWithFormat:
     @"mods: WARNING cannot restore original %@ (no backup, not in ISO)",rel]);}}
  else{
   if([fm removeItemAtPath:dst error:nil]||![fm fileExistsAtPath:dst])removed++;
   else{failed++;LogLine([NSString stringWithFormat:@"mods: remove added file failed %@",rel]);}}}}
 LogLine([NSString stringWithFormat:
  @"mods: restored %ld originals, removed %ld added files, %ld failed (previous set: %@)",
  restored,removed,failed,[state[@"mods"] componentsJoinedByString:@", "]?:@"-"]);
 return failed==0;}
static NSDictionary* BuildAssetsIndex(NSString*assets){
 NSMutableDictionary*byLower=[NSMutableDictionary dictionary];
 NSMutableDictionary*byName=[NSMutableDictionary dictionary];
 NSFileManager*fm=NSFileManager.defaultManager;
 for(NSString*rel in [fm enumeratorAtPath:assets]){
  if([rel isEqualToString:@".ufc3-installed"])continue;
  NSDictionary*attrs=[fm attributesOfItemAtPath:
   [assets stringByAppendingPathComponent:rel] error:nil];
  if(![attrs.fileType isEqualToString:NSFileTypeRegular])continue;
  byLower[rel.lowercaseString]=rel;
  NSString*name=rel.lastPathComponent.lowercaseString;
  NSMutableArray*arr=byName[name];
  if(!arr){arr=[NSMutableArray array];byName[name]=arr;}
  [arr addObject:rel];}
 return @{@"byLower":byLower,@"byName":byName};}
// Map a mod file to its target path inside assets, or nil + reason.
static NSString* MapModTarget(NSString*rel,NSString*prefix,
                              NSDictionary*index,NSString**reason,BOOL*inferred){
 *inferred=NO;
 NSString*target=[prefix stringByAppendingString:rel];
 NSString*low=target.lowercaseString;
 if([low isEqualToString:@"default.xex"]||[low hasPrefix:@"$systemupdate/"]){
  *reason=@"ไฟล์ระบบเกมที่แก้ไม่ได้";return nil;}
 if([low hasSuffix:@".iso"]||[low hasSuffix:@".img"]||IsArchiveName(low)||
    [low isEqualToString:@"ufc3.toml"]){
  *reason=@"ไม่ใช่ไฟล์มอดของเกม";return nil;}
 NSString*exact=index[@"byLower"][low];
 if(exact)return exact;
 // New file under DAT/: the game may or may not read it, but the path
 // is structurally valid, so allow it and log it as added.
 if([low hasPrefix:@"dat/"]){
  NSArray*comps=[target componentsSeparatedByString:@"/"];
  NSMutableArray*fixed=[NSMutableArray arrayWithObject:@"DAT"];
  for(NSUInteger i=1;i<comps.count;i++){
   NSString*c=comps[i];
   if(i==1)for(NSString*k in KnownDATSubdirs())
    if([k isEqualToString:c.lowercaseString])c=k;
   [fixed addObject:c];}
  return [fixed componentsJoinedByString:@"/"];}
 // Single-file / loose layout: infer from a unique file-name match.
 NSArray*matches=index[@"byName"][rel.lastPathComponent.lowercaseString];
 if(matches.count==1){*inferred=YES;return matches[0];}
 if(matches.count>1){
  *reason=[NSString stringWithFormat:@"ชื่อไฟล์ซ้ำในเกม %lu ที่ ต้องวางตามโฟลเดอร์ DAT ให้ถูกตำแหน่ง",
   (unsigned long)matches.count];
  return nil;}
 *reason=@"ไม่พบไฟล์นี้ในเกม โครงสร้างอาจผิดหรือเป็นมอดของเกม/เครื่องอื่น";
 return nil;}
static NSString* ModSetSignature(NSArray*mods){
 uint64_t hash=1469598103934665603ULL;
 NSFileManager*fm=NSFileManager.defaultManager;
 NSMutableString*seed=[NSMutableString stringWithFormat:@"thai=%d;",g_thai];
 for(NSDictionary*m in mods){
  if(![m[@"enabled"] boolValue]||![m[@"valid"] boolValue])continue;
  if([m[@"kind"] isEqualToString:@"zip"]||
     [m[@"kind"] isEqualToString:@"unsupported"])continue;
  if([m[@"kind"] isEqualToString:@"legacy"]&&!g_thai)continue;
  [seed appendFormat:@"%@|%@|",m[@"key"],m[@"order"]];
  NSString*root=m[@"root"]?:m[@"path"];
  NSArray*files=[m[@"kind"] isEqualToString:@"legacy"]
   ?LegacyModFiles(ModsDir()):EnumerateFiles(root);
  for(NSString*rel in files){
   if(IsSkippedModFile(rel)||IsArchiveName(rel))continue;
   NSDictionary*attrs=[fm attributesOfItemAtPath:
    [root stringByAppendingPathComponent:rel] error:nil];
   [seed appendFormat:@"%@:%llu:%lld;",rel,attrs.fileSize,
    (long long)attrs.fileModificationDate.timeIntervalSince1970];}}
 NSData*data=[seed dataUsingEncoding:NSUTF8StringEncoding];
 const uint8_t*bytes=(const uint8_t*)data.bytes;
 for(NSUInteger i=0;i<data.length;i++){hash^=bytes[i];hash*=1099511628211ULL;}
 return [NSString stringWithFormat:@"%llx",(unsigned long long)hash];}
static BOOL ApplyAllMods(NSString*assets,NSString*isoPath){
 NSFileManager*fm=NSFileManager.defaultManager;
 [fm createDirectoryAtPath:ModsDir() withIntermediateDirectories:YES attributes:nil error:nil];
 [fm createDirectoryAtPath:ModBackupsDir() withIntermediateDirectories:YES attributes:nil error:nil];
 // Extract pending zips first (enabled ones), so discovery below sees
 // them as normal folder mods with the same name and toggle state.
 for(NSString*e in [fm contentsOfDirectoryAtPath:ModsDir() error:nil]){
  if(![e.lowercaseString hasSuffix:@".zip"])continue;
  NSString*base=e.stringByDeletingPathExtension;
  if([fm fileExistsAtPath:[ModsDir() stringByAppendingPathComponent:base]])continue;
  if(!ModIsEnabled(base)){
   LogLine([NSString stringWithFormat:@"mods: zip '%@' is disabled, not extracted",e]);
   continue;}
  NSString*err=nil;
  NSArray*installed=InstallZipMod([ModsDir() stringByAppendingPathComponent:e],&err,nil);
  if(!installed)
   LogLine([NSString stringWithFormat:@"mods: WARNING zip '%@' not installed: %@",e,err]);}
 NSArray*mods=DiscoverMods();
 NSMutableArray*active=[NSMutableArray array];
 for(NSDictionary*m in mods){
  BOOL on=[m[@"enabled"] boolValue]&&[m[@"valid"] boolValue]&&
   ![m[@"kind"] isEqualToString:@"zip"]&&
   ![m[@"kind"] isEqualToString:@"unsupported"];
  if([m[@"kind"] isEqualToString:@"legacy"]&&!g_thai)on=NO;
  LogLine([NSString stringWithFormat:@"mods: %@ '%@' kind=%@ files=%@ size=%@%@",
   on?@"LOAD":@"skip",m[@"name"],m[@"kind"],m[@"files"],HumanSize([m[@"size"] unsignedLongLongValue]),
   [m[@"valid"] boolValue]?@"":[NSString stringWithFormat:@" invalid: %@",m[@"reason"]]]);
  if(on)[active addObject:m];}
 NSString*signature=ModSetSignature(mods);
 NSDictionary*state=ReadModState();
 NSString*marker=[assets stringByAppendingPathComponent:@".ufc3-installed"];
 NSDate*markerDate=[fm attributesOfItemAtPath:marker error:nil].fileModificationDate;
 NSDate*stateDate=[NSDate dateWithTimeIntervalSince1970:[state[@"time"] doubleValue]];
 BOOL sameSet=state&&[state[@"signature"] isEqualToString:signature]&&
  (!markerDate||[stateDate compare:markerDate]!=NSOrderedAscending);
 if(sameSet){
  BOOL allPresent=YES;
  for(NSDictionary*item in state[@"applied"]?:@[])
   if(![fm fileExistsAtPath:[assets stringByAppendingPathComponent:item[@"path"]]])
    allPresent=NO;
  if(allPresent){
   LogLine([NSString stringWithFormat:
    @"mods: set unchanged (%lu active), already applied, skipping re-copy",
    (unsigned long)active.count]);
   return YES;}
  LogLine(@"mods: applied files missing from assets, re-applying");}
 RestorePreviousMods(assets,isoPath);
 NSDictionary*index=BuildAssetsIndex(assets);
 NSMutableDictionary*appliedByPath=[NSMutableDictionary dictionary];
 NSMutableArray*appliedList=[NSMutableArray array];
 NSMutableArray*activeNames=[NSMutableArray array];
 long totalCopied=0,totalFailed=0,totalSkipped=0,totalConflicts=0,totalInferred=0;
 BOOL legacyWarned=NO;
 for(NSDictionary*m in active){
  [activeNames addObject:m[@"name"]];
  NSString*root=m[@"root"]?:m[@"path"];
  NSString*prefix=m[@"prefix"]?:@"";
  NSArray*files=[m[@"kind"] isEqualToString:@"legacy"]
   ?LegacyModFiles(ModsDir()):EnumerateFiles(root);
  long copied=0,failed=0,skipped=0,conflicts=0,logged=0;
  for(NSString*rel in files){
   @autoreleasepool{
   if(IsSkippedModFile(rel)||IsArchiveName(rel)){skipped++;continue;}
   NSString*reason=nil;BOOL inferred=NO;
   NSString*target=MapModTarget(rel,prefix,index,&reason,&inferred);
   if(!target){
    skipped++;
    if(logged<20){logged++;
     LogLine([NSString stringWithFormat:@"mods: skip %@/%@ (%@)",m[@"name"],rel,reason]);}
    continue;}
   if(inferred)totalInferred++;
   NSString*src=[root stringByAppendingPathComponent:rel];
   NSString*dst=[assets stringByAppendingPathComponent:target];
   NSDictionary*srcAttrs=[fm attributesOfItemAtPath:src error:nil];
   if([srcAttrs.fileType isEqualToString:NSFileTypeSymbolicLink]){
    skipped++;
    LogLine([NSString stringWithFormat:@"mods: skip symlink %@/%@",m[@"name"],rel]);
    continue;}
   if(appliedByPath[target]){
    conflicts++;
    if(conflicts<=20)
     LogLine([NSString stringWithFormat:
      @"mods: conflict %@ : '%@' overrides '%@' (later mod wins)",
      target,m[@"name"],appliedByPath[target]]);}
   else{
    // First touch of this path in this run: capture the pristine
    // original before overwriting. Prefer the ISO copy so a legacy
    // overlay from an older build cannot become the "original".
    NSString*backup=[ModBackupsDir() stringByAppendingPathComponent:target];
    BOOL hadOriginal=NO;
    if([fm fileExistsAtPath:backup])hadOriginal=YES;
    else if(IsoExtractFile(isoPath,target,backup)==1)hadOriginal=YES;
    else if([fm fileExistsAtPath:dst]){
     hadOriginal=CopySwapFile(dst,backup);
     if(hadOriginal&&!legacyWarned){legacyWarned=YES;
      LogLine(@"mods: WARNING no ISO original available for some files; "
              @"current assets used as baseline (disabling may not fully "
              @"revert mods applied by older builds)");}}
    [appliedList addObject:@{@"path":target,@"hadOriginal":@(hadOriginal)}];}
   if(CopySwapFile(src,dst)){
    copied++;appliedByPath[target]=m[@"name"];
    if(logged<200){logged++;
     LogLine([NSString stringWithFormat:@"mods: apply '%@' %@ -> %@ (%@)",
      m[@"name"],rel,target,HumanSize(srcAttrs.fileSize)]);}}
   else{
    failed++;
    LogLine([NSString stringWithFormat:@"mods: FAILED copy %@/%@ -> %@",
     m[@"name"],rel,target]);}}}
  LogLine([NSString stringWithFormat:
   @"mods: '%@' done: %ld applied, %ld skipped, %ld conflicts won, %ld failed",
   m[@"name"],copied,skipped,conflicts,failed]);
  totalCopied+=copied;totalFailed+=failed;
  totalSkipped+=skipped;totalConflicts+=conflicts;}
 WriteModState(@{@"signature":signature,
  @"time":@(NSDate.date.timeIntervalSince1970),
  @"mods":activeNames,@"applied":appliedList});
 // Sentinel: prove text/font files really landed in assets.
 NSString*ytx=[assets stringByAppendingPathComponent:@"DAT/ytx/EN"];
 NSString*fonts=[assets stringByAppendingPathComponent:@"DAT/fonts"];
 long ytxCount=0,fontCount=0;
 for(NSString*f in [fm contentsOfDirectoryAtPath:ytx error:nil])
  if([f.lowercaseString hasSuffix:@".ytx"])ytxCount++;
 for(NSString*f in [fm contentsOfDirectoryAtPath:fonts error:nil])
  if([f.lowercaseString hasSuffix:@".xpr"])fontCount++;
 LogLine([NSString stringWithFormat:
  @"mods: TOTAL %lu active mods (%@), %ld files applied, %ld skipped, "
  @"%ld conflicts, %ld inferred single-file, %ld failed | assets DAT/ytx/EN=%ld .ytx, DAT/fonts=%ld .xpr",
  (unsigned long)active.count,
  activeNames.count?[activeNames componentsJoinedByString:@" -> "]:@"none",
  totalCopied,totalSkipped,totalConflicts,totalInferred,totalFailed,
  ytxCount,fontCount]);
 return totalFailed==0;}

@interface UFCLauncherVC:UIViewController<UIDocumentPickerDelegate>
@property(nonatomic,strong)UILabel*status,*modsValue;
@property(nonatomic,strong)UIButton*playBtn,*importBtn;
@property(nonatomic,strong)UIProgressView*importProgress;
@property(nonatomic,strong)NSMutableArray<UIButton*>*fpsBtns,*resBtns,*presetBtns,*tabBtns;
@property(nonatomic,strong)NSMutableArray<UIStackView*>*tabStacks;
@property(nonatomic,strong)UIStackView*modsStack;
@property(nonatomic,copy)NSString*pickerMode;
@property(nonatomic,strong)CAGradientLayer*gradient;
@end
@implementation UFCLauncherVC
-(UIInterfaceOrientationMask)supportedInterfaceOrientations{return UIInterfaceOrientationMaskLandscape;}
-(UIInterfaceOrientation)preferredInterfaceOrientationForPresentation{return UIInterfaceOrientationLandscapeRight;}
-(BOOL)shouldAutorotate{return YES;}
-(BOOL)prefersStatusBarHidden{return YES;}
-(BOOL)prefersHomeIndicatorAutoHidden{return YES;}
-(void)forceLandscape{
 if(@available(iOS 16.0,*)){
  [self setNeedsUpdateOfSupportedInterfaceOrientations];
  UIWindowScene*scene=self.view.window.windowScene;
  if(scene)[scene requestGeometryUpdateWithPreferences:
   [[UIWindowSceneGeometryPreferencesIOS alloc]
    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape] errorHandler:nil];}
 [UIViewController attemptRotationToDeviceOrientation];}
-(void)viewWillAppear:(BOOL)animated{[super viewWillAppear:animated];
 [self setNeedsStatusBarAppearanceUpdate];[self forceLandscape];
 if(self.modsStack&&!g_importing)[self rebuildModsTab];
 [self refresh];}
-(void)viewDidAppear:(BOOL)animated{[super viewDidAppear:animated];[self forceLandscape];}
-(void)viewDidLayoutSubviews{[super viewDidLayoutSubviews];
 self.gradient.frame=self.view.bounds;
 if(self.view.window)self.view.frame=self.view.window.bounds;}
-(UILabel*)lab:(NSString*)t s:(CGFloat)s b:(BOOL)b col:(UIColor*)c{
 UILabel*l=[UILabel new];l.text=t;l.numberOfLines=0;l.textColor=c;
 l.font=b?[UIFont boldSystemFontOfSize:s]:[UIFont systemFontOfSize:s];
 l.translatesAutoresizingMaskIntoConstraints=NO;return l;}
-(UIButton*)btn:(NSString*)t s:(CGFloat)s{
 UIButton*b=[UIButton buttonWithType:UIButtonTypeSystem];
 [b setTitle:t forState:UIControlStateNormal];
 b.titleLabel.font=[UIFont boldSystemFontOfSize:s];
 b.titleLabel.adjustsFontSizeToFitWidth=YES;b.titleLabel.minimumScaleFactor=.7;
 [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
 b.backgroundColor=Track();b.layer.cornerRadius=12;
 b.translatesAutoresizingMaskIntoConstraints=NO;return b;}
-(UIStackView*)segment:(NSArray<NSString*>*)items tags:(NSArray<NSNumber*>*)tags width:(CGFloat)w selected:(NSInteger)sel{
 return [self segment:items tags:tags width:w selected:sel key:nil];}
-(UIStackView*)segment:(NSArray<NSString*>*)items tags:(NSArray<NSNumber*>*)tags width:(CGFloat)w selected:(NSInteger)sel key:(NSString*)key{
 UIStackView*s=[UIStackView new];s.axis=UILayoutConstraintAxisHorizontal;
 s.distribution=UIStackViewDistributionFillEqually;s.spacing=2;
 s.backgroundColor=C(.16,.09,.11,1);s.layer.cornerRadius=16;
 s.translatesAutoresizingMaskIntoConstraints=NO;
 for(NSUInteger i=0;i<items.count;i++){
  UIButton*b=[self btn:items[i] s:13];
  b.tag=tags?tags[i].intValue:0;b.layer.cornerRadius=14;b.accessibilityIdentifier=key;
  b.backgroundColor=((NSInteger)i==sel)?Accent():UIColor.clearColor;
  [b setTitleColor:((NSInteger)i==sel)?UIColor.whiteColor:UIColor.whiteColor forState:UIControlStateNormal];
  [b addTarget:self action:@selector(segTap:) forControlEvents:UIControlEventTouchUpInside];
  [s addArrangedSubview:b];}
 [s.heightAnchor constraintEqualToConstant:34].active=YES;
 NSLayoutConstraint*wc=[s.widthAnchor constraintEqualToConstant:w];
 wc.priority=750;wc.active=YES;
 return s;}
-(void)paintSeg:(UIButton*)b on:(BOOL)on{
 b.backgroundColor=on?Accent():UIColor.clearColor;
 [b setTitleColor:on?UIColor.whiteColor:UIColor.whiteColor forState:UIControlStateNormal];}
-(void)segTap:(UIButton*)b{
 for(UIView*x in b.superview.subviews)if([x isKindOfClass:UIButton.class])[self paintSeg:(UIButton*)x on:NO];
 [self paintSeg:b on:YES];
 NSString*k=b.accessibilityIdentifier; int v=(int)b.tag;
 if([self.fpsBtns containsObject:b])g_fps=v;
 else if([self.resBtns containsObject:b])g_res=v;
 else if([k isEqualToString:@"fxaa"])g_fxaa=v;
 else if([k isEqualToString:@"drawscale"])g_drawScale=v;
 else if([k isEqualToString:@"aniso"])g_aniso=v;
 else if([k isEqualToString:@"letterbox"])g_letterbox=v;
 else if([k isEqualToString:@"safe"])g_safeArea=v;
 else if([k isEqualToString:@"thai"])g_thai=v;
 SaveSettings();}
-(void)switchTap:(UISwitch*)sw{
 NSString*k=sw.accessibilityIdentifier; int v=sw.on?1:0;
 if([k hasPrefix:@"mod:"]){
  NSString*key=[k substringFromIndex:4];
  ModSetEnabled(key,sw.on);
  LogLine([NSString stringWithFormat:@"mods: '%@' %@ from menu",key,sw.on?@"enabled":@"disabled"]);
  if(self.modsValue)self.modsValue.text=ModsInfo();
  return;}
 if([k isEqualToString:@"vsync"])g_vsync=v;
 else if([k isEqualToString:@"msaa"])g_msaa=v;
 else if([k isEqualToString:@"dither"])g_dither=v;
 else if([k isEqualToString:@"mute"])g_mute=v;
 else if([k isEqualToString:@"rumble"])g_rumble=v;
 else if([k isEqualToString:@"fpscounter"])g_fpsCounter=v;
 else if([k isEqualToString:@"async"])g_asyncShader=v;
 else if([k isEqualToString:@"store"])g_storeShaders=v;
 else if([k isEqualToString:@"skip"])g_skipIncomplete=v;
 else if([k isEqualToString:@"depth"])g_depthConvert=v;
 SaveSettings();}
-(void)presetTap:(UIButton*)b{
 // tags encode fps*10000+res
 g_fps=(int)(b.tag/10000);g_res=(int)(b.tag%10000);SaveSettings();[self refresh];}
-(void)tabTap:(UIButton*)b{
 for(NSUInteger i=0;i<self.tabBtns.count;i++){
  [self paintSeg:self.tabBtns[i] on:(self.tabBtns[i]==b)];
  self.tabStacks[i].hidden=(self.tabBtns[i]!=b);}}
-(UISwitch*)sw:(BOOL)on{return [self sw:on key:nil];}
-(UISwitch*)sw:(BOOL)on key:(NSString*)key{UISwitch*s=[UISwitch new];s.on=on;s.onTintColor=Accent();
 s.accessibilityIdentifier=key;
 [s addTarget:self action:@selector(switchTap:) forControlEvents:UIControlEventValueChanged];
 s.translatesAutoresizingMaskIntoConstraints=NO;return s;}
-(UIView*)sliderCtl:(float)v{
 UIStackView*w=[UIStackView new];w.axis=UILayoutConstraintAxisHorizontal;w.spacing=10;
 w.alignment=UIStackViewAlignmentCenter;w.translatesAutoresizingMaskIntoConstraints=NO;
 UILabel*val=[self lab:[NSString stringWithFormat:@"%d%%",(int)lroundf(v*100)] s:14 b:NO col:UIColor.whiteColor];
 [val.widthAnchor constraintEqualToConstant:46].active=YES;val.textAlignment=NSTextAlignmentRight;
 UISlider*sl=[UISlider new];sl.value=v;sl.minimumTrackTintColor=Accent();
 sl.translatesAutoresizingMaskIntoConstraints=NO;
 [sl.widthAnchor constraintEqualToConstant:170].active=YES;
 // live % label via associated object trick: use tag + action
 sl.accessibilityLabel=@"pct";
 [sl addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
 [w addArrangedSubview:val];[w addArrangedSubview:sl];return w;}
-(void)sliderChanged:(UISlider*)sl{
 UIStackView*w=(UIStackView*)sl.superview;
 for(UIView*x in w.arrangedSubviews)if([x isKindOfClass:UILabel.class])
  ((UILabel*)x).text=[NSString stringWithFormat:@"%d%%",(int)lroundf(sl.value*100)];}
// Row: title + description left, control right (reference layout, own code)
-(UIView*)row:(NSString*)t desc:(NSString*)d control:(UIView*)ctl{
 UIView*v=[UIView new];v.translatesAutoresizingMaskIntoConstraints=NO;
 UILabel*tl=[self lab:t s:16 b:YES col:UIColor.whiteColor];tl.numberOfLines=1;
 tl.adjustsFontSizeToFitWidth=YES;tl.minimumScaleFactor=.75;
 UILabel*dl=[self lab:d?:@"" s:12 b:NO col:C(.82,.70,.72,1)];dl.numberOfLines=2;
 [v addSubview:tl];[v addSubview:dl];[v addSubview:ctl];
 [NSLayoutConstraint activateConstraints:@[
  [v.heightAnchor constraintGreaterThanOrEqualToConstant:d.length?62:48],
  [tl.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:18],
  [tl.topAnchor constraintEqualToAnchor:v.topAnchor constant:10],
  [tl.trailingAnchor constraintLessThanOrEqualToAnchor:ctl.leadingAnchor constant:-12],
  [dl.leadingAnchor constraintEqualToAnchor:tl.leadingAnchor],
  [dl.topAnchor constraintEqualToAnchor:tl.bottomAnchor constant:2],
  [dl.trailingAnchor constraintLessThanOrEqualToAnchor:ctl.leadingAnchor constant:-12],
  [dl.bottomAnchor constraintLessThanOrEqualToAnchor:v.bottomAnchor constant:-8],
  [ctl.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-18],
  [ctl.centerYAnchor constraintEqualToAnchor:v.centerYAnchor]]];
 return v;}
-(void)refresh{
 if(g_importing){self.playBtn.enabled=NO;self.importBtn.enabled=NO;return;}
 NSString*iso=FindISO();
 unsigned long long isoSz=iso?[[NSFileManager defaultManager]
  attributesOfItemAtPath:[Docs() stringByAppendingPathComponent:iso] error:nil].fileSize:0;
 // Build 43: show the disc size so Jo can tell original (7.8 GB)
 // from Reborn (30.7 GB), and warn that first Play extracts it.
 self.status.text=iso?[NSString stringWithFormat:
   @"เครื่องเย็น พร้อมเล่น\nไฟล์เกม: %@ (%.1f GB)%@",
   iso,isoSz/1073741824.0,
   isoSz>16ULL*1024*1024*1024?@"\nกดเล่นครั้งแรกจะแตกไฟล์ ใช้พื้นที่เพิ่มใกล้เคียงขนาดไฟล์":@""]
                     :@"ยังไม่มีไฟล์เกม\nเลือกไฟล์ ISO เพื่อเริ่มเล่น";
 self.playBtn.enabled=iso!=nil;self.playBtn.alpha=iso?1:.45;
 if(self.modsValue)self.modsValue.text=ModsInfo();
 for(UIButton*b in self.fpsBtns)[self paintSeg:b on:(b.tag==g_fps)];
 for(UIButton*b in self.resBtns)[self paintSeg:b on:(b.tag==g_res)];
 for(UIButton*b in self.presetBtns){
  BOOL on=(b.tag/10000==g_fps&&b.tag%10000==g_res);
  b.backgroundColor=on?C(.35,.08,.10,1):UIColor.clearColor;
  b.layer.borderColor=(on?Accent():C(.45,.25,.28,1)).CGColor;
  [b setTitleColor:on?Accent():UIColor.whiteColor forState:UIControlStateNormal];}}
-(void)viewDidLoad{[super viewDidLoad];LoadSettings();EnsureFolders();
 self.view.backgroundColor=C(.08,.05,.06,1);
 self.gradient=[CAGradientLayer layer];
 self.gradient.colors=@[(id)C(.18,.07,.09,1).CGColor,(id)C(.05,.03,.04,1).CGColor];
 self.gradient.startPoint=CGPointMake(0,0);self.gradient.endPoint=CGPointMake(1,1);
 [self.view.layer insertSublayer:self.gradient atIndex:0];
 UILayoutGuide*g=self.view.safeAreaLayoutGuide;
 // ---- Left column ----
 UIView*left=[UIView new];left.translatesAutoresizingMaskIntoConstraints=NO;
 [self.view addSubview:left];
 UIImageView*icon=[UIImageView new];
 icon.image=[UIImage imageWithContentsOfFile:[[NSBundle mainBundle] pathForResource:@"cover" ofType:@"jpg"]];
 icon.contentMode=UIViewContentModeScaleAspectFit;icon.clipsToBounds=YES;
 icon.backgroundColor=C(.05,.03,.04,1);
 icon.layer.cornerRadius=12;icon.translatesAutoresizingMaskIntoConstraints=NO;
 UILabel*title=[self lab:@"UFC Undisputed 3" s:24 b:YES col:UIColor.whiteColor];
 title.adjustsFontSizeToFitWidth=YES;title.minimumScaleFactor=.7;
 UILabel*ver=[self lab:@"เวอร์ชัน 1.5 build 45" s:13 b:NO col:C(.82,.70,.72,1)];
 self.status=[self lab:@"" s:13 b:NO col:C(.90,.82,.84,1)];
 self.status.numberOfLines=0;self.status.lineBreakMode=NSLineBreakByWordWrapping;self.status.adjustsFontSizeToFitWidth=YES;self.status.minimumScaleFactor=.75;
 UIButton*sel=[self btn:@"นำเข้า ISO" s:14];self.importBtn=sel;
 [sel addTarget:self action:@selector(selectISO) forControlEvents:UIControlEventTouchUpInside];
 self.importProgress=[[UIProgressView alloc]initWithProgressViewStyle:UIProgressViewStyleDefault];
 self.importProgress.progressTintColor=Accent();self.importProgress.trackTintColor=Track();
 self.importProgress.hidden=YES;self.importProgress.translatesAutoresizingMaskIntoConstraints=NO;
 UILabel*credit=[self lab:@"Credit: JoJo" s:13 b:YES col:Accent()];
 credit.textAlignment=NSTextAlignmentLeft;
 self.playBtn=[self btn:@"เล่น" s:20];
 self.playBtn.backgroundColor=Accent();self.playBtn.layer.cornerRadius=14;
 [self.playBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
 [self.playBtn addTarget:self action:@selector(play) forControlEvents:UIControlEventTouchUpInside];
 UIButton*save=[self btn:@"สำรองเซฟ" s:14];
 [save addTarget:self action:@selector(backupSave) forControlEvents:UIControlEventTouchUpInside];
 UIButton*log=[self btn:@"ส่งไฟล์ log" s:14];
 [log addTarget:self action:@selector(shareLog) forControlEvents:UIControlEventTouchUpInside];
 UIStackView*bottom=[UIStackView new];bottom.axis=UILayoutConstraintAxisHorizontal;
 bottom.distribution=UIStackViewDistributionFillEqually;bottom.spacing=10;
 bottom.translatesAutoresizingMaskIntoConstraints=NO;
 [bottom addArrangedSubview:save];[bottom addArrangedSubview:log];
 for(UIView*v in @[icon,title,ver,self.status,sel,self.importProgress,credit,self.playBtn,bottom])[left addSubview:v];
 [NSLayoutConstraint activateConstraints:@[
  [left.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
  [left.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
  [left.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
  [left.widthAnchor constraintEqualToAnchor:self.view.widthAnchor multiplier:.24],
  [left.widthAnchor constraintGreaterThanOrEqualToConstant:210],
  [left.widthAnchor constraintLessThanOrEqualToConstant:300],
  [icon.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [icon.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [icon.topAnchor constraintEqualToAnchor:left.topAnchor],
  [icon.heightAnchor constraintEqualToAnchor:icon.widthAnchor multiplier:(140.0/340.0)],
  [title.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [title.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [credit.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [credit.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [credit.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:6],
  [title.topAnchor constraintEqualToAnchor:credit.bottomAnchor constant:6],
  [ver.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [ver.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:2],
  [self.status.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [self.status.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [self.status.topAnchor constraintEqualToAnchor:ver.bottomAnchor constant:22],
  [sel.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [sel.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [sel.heightAnchor constraintEqualToConstant:40],
  [sel.topAnchor constraintEqualToAnchor:self.status.bottomAnchor constant:10],
  [self.importProgress.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [self.importProgress.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [self.importProgress.topAnchor constraintEqualToAnchor:sel.bottomAnchor constant:8],
  [self.importProgress.heightAnchor constraintEqualToConstant:6],
  [self.playBtn.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [self.playBtn.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [self.playBtn.heightAnchor constraintEqualToConstant:56],
  [self.playBtn.bottomAnchor constraintEqualToAnchor:bottom.topAnchor constant:-10],
  [bottom.leadingAnchor constraintEqualToAnchor:left.leadingAnchor],
  [bottom.trailingAnchor constraintEqualToAnchor:left.trailingAnchor],
  [bottom.heightAnchor constraintEqualToConstant:44],
  [bottom.bottomAnchor constraintEqualToAnchor:left.bottomAnchor]]];
 // ---- Right: preset pills + tabs + panel ----
 UIStackView*presets=[UIStackView new];presets.axis=UILayoutConstraintAxisHorizontal;
 presets.distribution=UIStackViewDistributionFillEqually;presets.spacing=10;
 presets.translatesAutoresizingMaskIntoConstraints=NO;[self.view addSubview:presets];
 self.presetBtns=[NSMutableArray array];
 NSArray*presetDefs=@[@[@"ประหยัดแบต",@30448],@[@"ลื่น 30",@30512],@[@"ลื่น 60",@60512],@[@"คมชัด",@60720]];
 for(NSArray*d in presetDefs){
  UIButton*b=[self btn:d[0] s:15];b.tag=[d[1] intValue];b.layer.cornerRadius=14;
  b.layer.borderWidth=1.5;b.backgroundColor=UIColor.clearColor;
  [b addTarget:self action:@selector(presetTap:) forControlEvents:UIControlEventTouchUpInside];
  [presets addArrangedSubview:b];[self.presetBtns addObject:b];}
 UIStackView*tabs=[UIStackView new];tabs.axis=UILayoutConstraintAxisHorizontal;
 tabs.distribution=UIStackViewDistributionFillEqually;tabs.spacing=2;
 tabs.backgroundColor=Track();tabs.layer.cornerRadius=18;
 tabs.translatesAutoresizingMaskIntoConstraints=NO;[self.view addSubview:tabs];
 self.tabBtns=[NSMutableArray array];
 for(NSString*t in @[@"ภาพ",@"เสียงและจอย",@"ทั่วไป",@"มอด",@"ขั้นสูง"]){
  UIButton*b=[self btn:t s:14];b.layer.cornerRadius=16;b.backgroundColor=UIColor.clearColor;
  [b addTarget:self action:@selector(tabTap:) forControlEvents:UIControlEventTouchUpInside];
  [tabs addArrangedSubview:b];[self.tabBtns addObject:b];}
 UIScrollView*scroll=[UIScrollView new];
 scroll.backgroundColor=Panel();scroll.layer.cornerRadius=18;
 scroll.layer.borderWidth=1;scroll.layer.borderColor=C(.40,.18,.20,1).CGColor;
 scroll.showsVerticalScrollIndicator=NO;scroll.translatesAutoresizingMaskIntoConstraints=NO;
 [self.view addSubview:scroll];
 [NSLayoutConstraint activateConstraints:@[
  [presets.leadingAnchor constraintEqualToAnchor:left.trailingAnchor constant:16],
  [presets.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
  [presets.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
  [presets.heightAnchor constraintEqualToConstant:46],
  [tabs.leadingAnchor constraintEqualToAnchor:presets.leadingAnchor],
  [tabs.trailingAnchor constraintEqualToAnchor:presets.trailingAnchor],
  [tabs.topAnchor constraintEqualToAnchor:presets.bottomAnchor constant:10],
  [tabs.heightAnchor constraintEqualToConstant:38],
  [scroll.leadingAnchor constraintEqualToAnchor:presets.leadingAnchor],
  [scroll.trailingAnchor constraintEqualToAnchor:presets.trailingAnchor],
  [scroll.topAnchor constraintEqualToAnchor:tabs.bottomAnchor constant:10],
  [scroll.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12]]];
 // controls
 UIStackView*fps=[self segment:@[@"30",@"60"] tags:@[@30,@60] width:150 selected:(g_fps==30?0:1)];
 self.fpsBtns=[NSMutableArray arrayWithArray:fps.arrangedSubviews];
 UIStackView*res=[self segment:@[@"448p",@"512p",@"576p",@"640p",@"720p"] tags:@[@448,@512,@576,@640,@720] width:330 selected:(g_res==448?0:(g_res==512?1:(g_res==576?2:(g_res==640?3:4))))];
 self.resBtns=[NSMutableArray arrayWithArray:res.arrangedSubviews];
 self.modsValue=[self lab:@"" s:14 b:NO col:C(.90,.82,.84,1)];
 self.modsValue.textAlignment=NSTextAlignmentRight;
 UIButton*save2=[self btn:@"สำรองเซฟ" s:14];save2.backgroundColor=UIColor.clearColor;
 [save2 setTitleColor:Accent() forState:UIControlStateNormal];
 [save2 addTarget:self action:@selector(backupSave) forControlEvents:UIControlEventTouchUpInside];
 // tab row definitions: title, description, control
 NSArray*tabDefs=@[
  @[@[@"เฟรมเรตเกม",@"60 คือความเร็วจริงของเกมเดิม ต่ำกว่า 60 เกมจะช้าลงทั้งเกม ไม่ใช่แค่เฟรมตก",fps],
    @[@"ความละเอียดฉาก",@"มีผลกับความลื่นมากที่สุด ยิ่งต่ำยิ่งลื่นและเย็น แต่ฉากเบลอขึ้น",res],
    @[@"ความละเอียดภายใน",@"2x คมกว่าเดิมมากแต่เครื่องร้อนและเสี่ยงเด้ง ค่าเงียบเดิมของตัวพอร์ตคือ 2x Build 42 ตั้ง 1x ให้ 60 เฟรมนิ่งก่อน",[self segment:@[@"1x",@"2x"] tags:@[@1,@2] width:150 selected:(g_drawScale==2?1:0) key:@"drawscale"]],
    @[@"กรองพื้นผิวเอียง",@"พื้นเวทีและผิวที่มองเอียงคมขึ้น แลกกับแรงเครื่องเล็กน้อย",[self segment:@[@"เดิม",@"4x",@"8x",@"16x"] tags:@[@-1,@3,@4,@5] width:260 selected:(g_aniso==-1?0:(g_aniso==3?1:(g_aniso==4?2:3))) key:@"aniso"]],
    @[@"ซิงก์จอ",@"รอจอวาดเสร็จก่อนส่งเฟรมใหม่ ภาพไม่ฉีกแต่หน่วงขึ้นเล็กน้อย",[self sw:g_vsync key:@"vsync"]],
    @[@"ลดรอยหยัก FXAA",@"ขอบวัตถุเรียบขึ้น แต่ภาพนุ่มลงเล็กน้อย",[self segment:@[@"ปิด",@"FXAA",@"FXAA สูง"] tags:@[@0,@1,@2] width:240 selected:g_fxaa key:@"fxaa"]],
    @[@"ลดรอยหยัก MSAA 2x",@"ขอบในฉากเรียบขึ้นแบบดั้งเดิมของเครื่องเกม ปิดแล้วลื่นขึ้น",[self sw:g_msaa key:@"msaa"]],
    @[@"สัดส่วนภาพ",@"16:9 คือสัดส่วนจริงของเกม เต็มจอจะยืดภาพออกด้านข้าง",[self segment:@[@"16:9",@"ยืดเต็มจอ"] tags:@[@1,@0] width:180 selected:(g_letterbox?0:1) key:@"letterbox"]],
    @[@"ขอบภาพปลอดภัย",@"ต่ำกว่า 100% เกมยอมตัดขอบภาพทิ้งแทนแถบดำ",[self segment:@[@"80%",@"90%",@"100%"] tags:@[@80,@90,@100] width:220 selected:(g_safeArea<=80?0:(g_safeArea<=90?1:2)) key:@"safe"]],
    @[@"เกลี่ยสีภาพ",@"ลดแถบสีเป็นชั้น ๆ ในฉากมืด",[self sw:g_dither key:@"dither"]],
    @[@"แสดงตัวเลข FPS",@"โชว์เฟรมเรตจริงมุมจอตอนเล่น",[self sw:g_fpsCounter key:@"fpscounter"]]],
  @[@[@"ปิดเสียงเกม",@"ปิดเสียงทั้งหมดจากตัวเกม",[self sw:g_mute key:@"mute"]],
    @[@"สั่นจอยจริง",@"เกมสั่นจอยที่ต่ออยู่ตอนโดนโจมตีหรือล้ม",[self sw:g_rumble key:@"rumble"]]],
  @[@[@"ภาษาเกม",@"ไทยเปิดมอดหลักในโฟลเดอร์ mods English ปิดเฉพาะมอดหลัก มอดแยกยังตามสวิตช์ในแท็บมอด",[self segment:@[@"ไทย",@"English"] tags:@[@1,@0] width:170 selected:(g_thai?0:1) key:@"thai"]],
    @[@"มอดที่เปิดอยู่",@"เปิดปิดและเรียงลำดับมอดได้ในแท็บมอด",self.modsValue],
    @[@"สำรองเซฟ",@"แชร์ไฟล์เซฟออกไปเก็บ ไม่ใช่เซฟคลาวด์",save2]],
  @[@[@"เตรียมเอฟเฟกต์เบื้องหลัง",@"กระตุกน้อยลงเมื่อเข้าฉากใหม่",[self sw:g_asyncShader key:@"async"]],
    @[@"เก็บเอฟเฟกต์ไว้ใช้ซ้ำ",@"ฉากที่เคยเข้าจะลื่นตั้งแต่แรก เปิดเกมครั้งต่อไป",[self sw:g_storeShaders key:@"store"]],
    @[@"ข้ามเฟรมเอฟเฟกต์ไม่ครบ",@"กันภาพกะพริบตอนเอฟเฟกต์ยังเตรียมไม่เสร็จ",[self sw:g_skipIncomplete key:@"skip"]],
    @[@"คำนวณความลึกภาพละเอียด",@"เปิดเฉพาะเมื่อผิวภาพมีจุดหรือลายแปลก หนักขึ้นเล็กน้อย",[self sw:g_depthConvert key:@"depth"]]]];
 self.tabStacks=[NSMutableArray array];
 for(NSArray*rowsDef in tabDefs){
  UIStackView*rows=[UIStackView new];rows.axis=UILayoutConstraintAxisVertical;
  rows.translatesAutoresizingMaskIntoConstraints=NO;[scroll addSubview:rows];
  for(NSArray*d in rowsDef)[rows addArrangedSubview:[self row:d[0] desc:d[1] control:d[2]]];
  [NSLayoutConstraint activateConstraints:@[
   [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
   [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
   [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
   [rows.bottomAnchor constraintLessThanOrEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
   [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]]];
  [self.tabStacks addObject:rows];}
 // Build 41: dynamic Mods tab (list rebuilt from Documents/mods).
 self.modsStack=[UIStackView new];
 self.modsStack.axis=UILayoutConstraintAxisVertical;
 self.modsStack.translatesAutoresizingMaskIntoConstraints=NO;
 [scroll addSubview:self.modsStack];
 [NSLayoutConstraint activateConstraints:@[
  [self.modsStack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
  [self.modsStack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
  [self.modsStack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
  [self.modsStack.bottomAnchor constraintLessThanOrEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
  [self.modsStack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]]];
 [self.tabStacks insertObject:self.modsStack atIndex:3];
 [self rebuildModsTab];
 [self tabTap:self.tabBtns[0]];
 [self refresh];}
-(void)rebuildModsTab{
 if(!self.modsStack)return;
 for(UIView*v in [self.modsStack.arrangedSubviews copy]){
  [self.modsStack removeArrangedSubview:v];[v removeFromSuperview];}
 UIButton*importBtn=[self btn:@"นำเข้ามอด" s:14];
 importBtn.backgroundColor=Accent();
 [importBtn addTarget:self action:@selector(importMod) forControlEvents:UIControlEventTouchUpInside];
 [importBtn.widthAnchor constraintEqualToConstant:150].active=YES;
 [self.modsStack addArrangedSubview:[self row:@"มอดของเกม"
  desc:@"นำเข้า zip โฟลเดอร์ หรือไฟล์เดี่ยว มอดตัวล่างทับตัวบนเมื่อไฟล์ชนกัน"
  control:importBtn]];
 UIButton*refreshBtn=[self btn:@"ตรวจมอดใหม่" s:14];
 [refreshBtn addTarget:self action:@selector(rebuildModsTab) forControlEvents:UIControlEventTouchUpInside];
 [refreshBtn.widthAnchor constraintEqualToConstant:150].active=YES;
 [self.modsStack addArrangedSubview:[self row:@"วางไฟล์เองในแอปไฟล์"
  desc:@"โฟลเดอร์ mods ใส่ได้หลายโฟลเดอร์ แต่ละโฟลเดอร์คือหนึ่งมอด กดตรวจมอดใหม่หลังวางไฟล์"
  control:refreshBtn]];
 NSArray*mods=DiscoverMods();
 if(!mods.count){
  UILabel*none=[self lab:@"ยังไม่มีมอด" s:14 b:NO col:C(.90,.82,.84,1)];
  none.textAlignment=NSTextAlignmentRight;
  [self.modsStack addArrangedSubview:[self row:@"ยังไม่มีมอด"
   desc:@"กดนำเข้ามอด หรือวางโฟลเดอร์มอดในโฟลเดอร์ mods ของแอป"
   control:none]];
  return;}
 long idx=0;
 for(NSDictionary*m in mods){
  idx++;
  NSMutableString*desc=[NSMutableString string];
  if(m[@"meta"])[desc appendFormat:@"%@ • ",m[@"meta"]];
  if([m[@"kind"] isEqualToString:@"zip"])
   [desc appendFormat:@"ไฟล์ zip %@ แตกให้เองตอนกดเล่น",HumanSize([m[@"size"] unsignedLongLongValue])];
  else if(![m[@"valid"] boolValue])
   [desc appendFormat:@"ใช้ไม่ได้: %@",m[@"reason"]];
  else
   [desc appendFormat:@"%@ ไฟล์ • %@%@",
    m[@"files"],HumanSize([m[@"size"] unsignedLongLongValue]),
    [m[@"kind"] isEqualToString:@"legacy"]?@" • มอดหลัก โหลดก่อนตัวอื่น":@""];
  UIStackView*ctl=[UIStackView new];
  ctl.axis=UILayoutConstraintAxisHorizontal;ctl.spacing=8;
  ctl.alignment=UIStackViewAlignmentCenter;
  ctl.translatesAutoresizingMaskIntoConstraints=NO;
  if(![m[@"kind"] isEqualToString:@"legacy"]){
   UIButton*up=[self btn:@"▲" s:13];up.tag=-1;
   up.accessibilityIdentifier=[@"ord:" stringByAppendingString:m[@"key"]];
   [up addTarget:self action:@selector(modOrderTap:) forControlEvents:UIControlEventTouchUpInside];
   [up.widthAnchor constraintEqualToConstant:40].active=YES;
   UIButton*down=[self btn:@"▼" s:13];down.tag=1;
   down.accessibilityIdentifier=[@"ord:" stringByAppendingString:m[@"key"]];
   [down addTarget:self action:@selector(modOrderTap:) forControlEvents:UIControlEventTouchUpInside];
   [down.widthAnchor constraintEqualToConstant:40].active=YES;
   [ctl addArrangedSubview:up];[ctl addArrangedSubview:down];}
  UISwitch*sw=[self sw:[m[@"enabled"] boolValue]
                    key:[@"mod:" stringByAppendingString:m[@"key"]]];
  sw.enabled=[m[@"valid"] boolValue];
  [ctl addArrangedSubview:sw];
  [self.modsStack addArrangedSubview:
   [self row:[NSString stringWithFormat:@"%ld. %@",idx,m[@"name"]]
        desc:desc control:ctl]];}}
-(void)modOrderTap:(UIButton*)b{
 NSString*key=[b.accessibilityIdentifier substringFromIndex:4];
 NSMutableArray*named=[NSMutableArray array];
 for(NSDictionary*m in DiscoverMods())
  if(![m[@"kind"] isEqualToString:@"legacy"])[named addObject:m];
 long at=-1;
 for(NSUInteger i=0;i<named.count;i++)
  if([named[i][@"key"] isEqualToString:key])at=(long)i;
 long swapWith=at+b.tag;
 if(at<0||swapWith<0||swapWith>=(long)named.count)return;
 [named exchangeObjectAtIndex:at withObjectAtIndex:swapWith];
 NSMutableDictionary*order=[ModPrefs(@"ufc41_mod_order") mutableCopy];
 for(NSUInteger i=0;i<named.count;i++)
  order[named[i][@"key"]]=@((long)(i+1)*10);
 [NSUserDefaults.standardUserDefaults setObject:order forKey:@"ufc41_mod_order"];
 [NSUserDefaults.standardUserDefaults synchronize];
 LogLine([NSString stringWithFormat:@"mods: order changed, '%@' moved %@",
  key,b.tag<0?@"up":@"down"]);
 [self rebuildModsTab];}
-(void)importMod{
 if(g_importing){LogLine(@"mod import: ignored, busy");return;}
 self.pickerMode=@"mod";
 UIDocumentPickerViewController*pk=[[UIDocumentPickerViewController alloc]
  initWithDocumentTypes:@[@"public.data",@"public.folder"]
                 inMode:UIDocumentPickerModeOpen];
 pk.delegate=self;
 pk.allowsMultipleSelection=YES;
 [self presentViewController:pk animated:YES completion:nil];}
-(void)handleModImport:(NSArray<NSURL*>*)urls{
 if(g_importing||!urls.count)return;
 g_importing=YES;
 self.playBtn.enabled=NO;self.importBtn.enabled=NO;
 self.importProgress.hidden=NO;self.importProgress.progress=0;
 self.status.text=@"กำลังนำเข้ามอด\nอย่าปิดแอป";
 __block UIBackgroundTaskIdentifier bgTask=
  [UIApplication.sharedApplication beginBackgroundTaskWithName:@"ufc3-mod-import"
   expirationHandler:^{LogLine(@"mod import: background time expired");}];
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  NSFileManager*fm=NSFileManager.defaultManager;
  NSMutableArray*results=[NSMutableArray array];
  long total=(long)urls.count,doneItems=0;
  for(NSURL*u in urls){
   @autoreleasepool{
   doneItems++;
   NSString*name=u.lastPathComponent?:@"มอด";
   NSString*low=name.lowercaseString;
   BOOL sc=[u startAccessingSecurityScopedResource];
   BOOL isDir=NO;
   [fm fileExistsAtPath:u.path isDirectory:&isDir];
   LogLine([NSString stringWithFormat:@"mod import: %@ isDir=%d",name,isDir]);
   if(isDir){
    NSString*destName=UniqueModFolderName(name);
    NSString*dest=[ModsDir() stringByAppendingPathComponent:destName];
    NSError*err=nil;
    if([fm copyItemAtPath:u.path toPath:dest error:&err]){
     NSString*prefix=nil,*reason=nil;
     if(ResolveModRoot(dest,&prefix,&reason,0)){
      [results addObject:[NSString stringWithFormat:@"ติดตั้งมอด %@ แล้ว",destName]];
      LogLine([NSString stringWithFormat:@"mod import: folder mod '%@' installed",destName]);}
     else{
      [fm removeItemAtPath:dest error:nil];
      [results addObject:[NSString stringWithFormat:@"%@ ใช้ไม่ได้: %@",name,reason]];
      LogLine([NSString stringWithFormat:@"mod import: folder %@ rejected: %@",name,reason]);}}
    else[results addObject:[NSString stringWithFormat:@"คัดลอก %@ ไม่ได้: %@",
     name,err.localizedDescription]];}
   else if([low hasSuffix:@".zip"]){
    NSString*err=nil;
    NSArray*installed=InstallZipMod(u.path,&err,^(long done,long all,NSString*entry){
     dispatch_async(dispatch_get_main_queue(),^{
      self.importProgress.progress=all?(float)done/(float)all:0;
      self.status.text=[NSString stringWithFormat:
       @"กำลังแตกมอด %@\nไฟล์ %ld/%ld อย่าปิดแอป",name,done,all];});});
    if(installed)
     [results addObject:[NSString stringWithFormat:@"ติดตั้งมอด %@ แล้ว",
      [installed componentsJoinedByString:@", "]]];
    else[results addObject:[NSString stringWithFormat:@"%@ ใช้ไม่ได้: %@",name,err]];}
   else if([low hasSuffix:@".rar"]||[low hasSuffix:@".7z"])
    [results addObject:[NSString stringWithFormat:
     @"%@ แตกในแอปไม่ได้ ให้แตกเป็นโฟลเดอร์หรือ zip ก่อน",name]];
   else if([low hasSuffix:@".iso"]||[low hasSuffix:@".img"])
    [results addObject:[NSString stringWithFormat:
     @"%@ คือไฟล์เกม ใช้ปุ่มนำเข้า ISO ไม่ใช่ปุ่มมอด",name]];
   else{
    // Single-file mod: keep it in its own folder; the destination is
    // inferred at Play when the name matches exactly one game file.
    NSString*destName=UniqueModFolderName(name.stringByDeletingPathExtension);
    NSString*destDir=[ModsDir() stringByAppendingPathComponent:destName];
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES
                   attributes:nil error:nil];
    NSError*err=nil;
    if([fm copyItemAtPath:u.path
                   toPath:[destDir stringByAppendingPathComponent:name] error:&err]){
     [results addObject:[NSString stringWithFormat:
      @"ติดตั้งมอดไฟล์เดี่ยว %@ แล้ว ตรวจตำแหน่งตอนกดเล่น",name]];
     LogLine([NSString stringWithFormat:@"mod import: single-file mod '%@' installed",name]);}
    else{
     [fm removeItemAtPath:destDir error:nil];
     [results addObject:[NSString stringWithFormat:@"คัดลอก %@ ไม่ได้: %@",
      name,err.localizedDescription]];}}
   if(sc)[u stopAccessingSecurityScopedResource];
   float frac=(float)doneItems/(float)total;
   dispatch_async(dispatch_get_main_queue(),^{
    self.importProgress.progress=frac;});}}
  if(bgTask!=UIBackgroundTaskInvalid){
   [UIApplication.sharedApplication endBackgroundTask:bgTask];
   bgTask=UIBackgroundTaskInvalid;}
  NSString*summary=[results componentsJoinedByString:@"\n"];
  LogLine([NSString stringWithFormat:@"mod import: finished: %@",summary]);
  dispatch_async(dispatch_get_main_queue(),^{
   g_importing=NO;
   self.importProgress.hidden=YES;self.importBtn.enabled=YES;
   [self rebuildModsTab];
   [self refresh];
   self.status.text=summary.length?summary:@"นำเข้ามอดเสร็จ";});});}
-(void)selectISO{
 if(g_importing){LogLine(@"import: ignored, already importing");return;}
 self.pickerMode=@"iso";
 // Build 40: Open mode, not Import mode. Import mode made iOS copy the
 // whole ~7.8 GB file into Documents/Inbox first, then we copied it
 // again to its final name: double disk use, double time, and the Inbox
 // copy was never deleted. Open mode hands us the original file and we
 // chunk-copy it ourselves with progress.
 UIDocumentPickerViewController*pk=[[UIDocumentPickerViewController alloc]
  initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeOpen];
 pk.delegate=self;[self presentViewController:pk animated:YES completion:nil];}
-(void)documentPicker:(UIDocumentPickerViewController*)c didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls{
 if([self.pickerMode isEqualToString:@"mod"]){[self handleModImport:urls];return;}
 NSURL*u=urls.firstObject;if(!u)return;
 if(g_importing){LogLine(@"import: ignored, already importing");return;}
 NSString*name=u.lastPathComponent?:@"(unknown)";
 NSString*low=name.lowercaseString;
 LogLine([NSString stringWithFormat:@"import: picked %@",name]);
 if(!([low hasSuffix:@".iso"]||[low hasSuffix:@".img"])){
  LogLine(@"import: rejected, not .iso/.img");
  self.status.text=@"ไฟล์นี้ไม่ใช่ไฟล์เกม\nเลือกไฟล์ .iso หรือ .img เท่านั้น";return;}
 g_importing=YES;
 self.playBtn.enabled=NO;self.importBtn.enabled=NO;
 self.importProgress.hidden=NO;self.importProgress.progress=0;
 self.status.text=@"กำลังนำเข้าไฟล์เกม 0%\nอย่าปิดแอป";
 __block UIBackgroundTaskIdentifier bgTask=
  [UIApplication.sharedApplication beginBackgroundTaskWithName:@"ufc3-iso-import"
   expirationHandler:^{LogLine(@"import: background time expired");}];
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  NSFileManager*fm=NSFileManager.defaultManager;
  NSString*dest=[Docs() stringByAppendingPathComponent:@"UFC Undisputed 3.iso"];
  NSString*tmp=[dest stringByAppendingString:@".importing"];
  NSString*backup=[dest stringByAppendingString:@".old"];
  NSString*err=nil; BOOL ok=NO;
  BOOL sc=[u startAccessingSecurityScopedResource];
  LogLine([NSString stringWithFormat:@"import: security-scoped access=%d",sc]);
  unsigned long long srcSize=[fm attributesOfItemAtPath:u.path error:nil].fileSize;
  NSDictionary*fs=[fm attributesOfFileSystemForPath:Docs() error:nil];
  unsigned long long freeSpace=[fs[NSFileSystemFreeSize] unsignedLongLongValue];
  NSString*prevISO=FindISO();
  unsigned long long prevSize=prevISO?
   [fm attributesOfItemAtPath:[Docs() stringByAppendingPathComponent:prevISO] error:nil].fileSize:0;
  LogLine([NSString stringWithFormat:@"import: source=%@ size=%llu free=%llu previous=%@ (%llu bytes)",
   name,srcSize,freeSpace,prevISO?:@"(none)",prevSize]);
  // Build 43: cap raised 16 GB -> 40 GB so the 30.71 GB Reborn mod
  // disc imports. Free space is NOT refused up front any more: an
  // APFS clone needs almost no extra space, so try that first and
  // only demand srcSize free for the chunk-copy fallback.
  if(srcSize<100ULL*1024*1024)
   err=@"ไฟล์เล็กผิดปกติ อาจไม่ใช่ไฟล์เกม UFC";
  else if(srcSize>40ULL*1024*1024*1024)
   err=[NSString stringWithFormat:
    @"ไฟล์ใหญ่เกินไป (%.1f GB) เกม UFC รองรับสูงสุด 40 GB",
    srcSize/1073741824.0];
  if(!err&&[fm fileExistsAtPath:tmp]){
   LogLine(@"import: removing stale .importing before copy");
   [fm removeItemAtPath:tmp error:nil];}
  NSFileHandle*inH=nil,*outH=nil;
  unsigned long long copied=0;
  BOOL cloned=NO;
  if(!err){
   // APFS clone: shares blocks with the source, so importing a
   // 30 GB disc costs ~0 extra GB and finishes instantly. Fails
   // cleanly across volumes/providers; then we chunk-copy below.
   errno=0;
   int rc=copyfile(u.path.UTF8String,tmp.UTF8String,NULL,COPYFILE_CLONE);
   unsigned long long cloneSize=[fm attributesOfItemAtPath:tmp error:nil].fileSize;
   if(rc==0&&cloneSize==srcSize){
    cloned=YES;copied=srcSize;
    LogLine([NSString stringWithFormat:
     @"import: APFS clone ok (%llu bytes, no extra disk used)",srcSize]);
    dispatch_async(dispatch_get_main_queue(),^{
     self.importProgress.progress=1;
     self.status.text=@"กำลังนำเข้าไฟล์เกม 100%\nอย่าปิดแอป";});}
   else{
    LogLine([NSString stringWithFormat:
     @"import: clone unavailable rc=%d errno=%d (%s), falling back to chunk copy",
     rc,errno,strerror(errno)]);
    [fm removeItemAtPath:tmp error:nil];
    freeSpace=FreeSpaceBytes();
    if(freeSpace<srcSize+256ULL*1024*1024)
     err=[NSString stringWithFormat:
      @"พื้นที่เครื่องไม่พอนำเข้าไฟล์เกม\nไฟล์เกม %.1f GB เครื่องเหลือ %.1f GB\nต้องเคลียร์อีก %.1f GB แล้วนำเข้าใหม่",
      srcSize/1073741824.0,freeSpace/1073741824.0,
      (srcSize+256ULL*1024*1024-freeSpace)/1073741824.0];
    else if(![fm createFileAtPath:tmp contents:nil attributes:nil])
     err=@"สร้างไฟล์ชั่วคราวไม่ได้ พื้นที่อาจเต็ม";}}
  if(!err&&!cloned){
   inH=[NSFileHandle fileHandleForReadingAtPath:u.path];
   outH=[NSFileHandle fileHandleForWritingAtPath:tmp];
   if(!inH||!outH)err=@"เปิดไฟล์ต้นทางหรือไฟล์ชั่วคราวไม่ได้ (ถ้าไฟล์อยู่บน iCloud ให้ดาวน์โหลดลงเครื่องในแอปไฟล์ก่อน)";}
  if(!err&&!cloned){
   LogLine(@"import: chunk copy start (1 MB chunks, background queue)");
   int lastPct=-1,lastLogged=-10;
   @try{
    while(copied<srcSize){
     @autoreleasepool{
      unsigned long long remain=srcSize-copied;
      NSUInteger chunk=(NSUInteger)MIN(remain,1024ULL*1024);
      NSData*data=[inH readDataOfLength:chunk];
      if(data.length==0){err=@"อ่านไฟล์ต้นทางไม่ครบ ไฟล์อาจเสียหายหรือยังดาวน์โหลดจาก iCloud ไม่เสร็จ";break;}
      [outH writeData:data];
      copied+=data.length;
      int pct=(int)(copied*100/srcSize);
      if(pct>=lastLogged+10){lastLogged=pct;
       LogLine([NSString stringWithFormat:@"import: progress %d%% (%llu/%llu bytes)",pct,copied,srcSize]);}
      if(pct!=lastPct){lastPct=pct;
       float frac=(float)copied/(float)srcSize;
       dispatch_async(dispatch_get_main_queue(),^{
        self.importProgress.progress=frac;
        self.status.text=[NSString stringWithFormat:@"กำลังนำเข้าไฟล์เกม %d%%\nอย่าปิดแอป",pct];});}}}}
   @catch(NSException*e){
    err=[NSString stringWithFormat:@"คัดลอกไฟล์ไม่ได้: %@ (พื้นที่เครื่องอาจเต็ม)",e.reason];
    LogLine([NSString stringWithFormat:@"import: copy exception %@",e.reason]);}}
  @try{[outH synchronizeFile];}@catch(NSException*e){}
  @try{[inH closeFile];}@catch(NSException*e){}
  @try{[outH closeFile];}@catch(NSException*e){}
  if(sc)[u stopAccessingSecurityScopedResource];
  unsigned long long tmpSize=[fm attributesOfItemAtPath:tmp error:nil].fileSize;
  LogLine([NSString stringWithFormat:@"import: copy done copied=%llu tmpSize=%llu sourceSize=%llu error=%@",
   copied,tmpSize,srcSize,err?:@"(none)"]);
  if(!err&&(copied!=srcSize||tmpSize!=srcSize))
   err=@"คัดลอกไฟล์ไม่ครบ ขนาดไฟล์ไม่ตรงต้นทาง";
  if(err){
   // Old ISO is untouched: only the temp file goes away.
   [fm removeItemAtPath:tmp error:nil];
   LogLine(@"import: failed, temp removed, previous ISO kept");}
  else{
   // Swap only after the copy is verified complete. The old file is
   // renamed aside first and restored if the swap itself fails.
   [fm removeItemAtPath:backup error:nil];
   BOOL hadDest=[fm fileExistsAtPath:dest];
   NSError*merr=nil;
   if(hadDest&&![fm moveItemAtPath:dest toPath:backup error:&merr])
    err=[NSString stringWithFormat:@"ย้ายไฟล์เกมเก่าไม่ได้: %@",merr.localizedDescription];
   if(!err&&![fm moveItemAtPath:tmp toPath:dest error:&merr]){
    err=[NSString stringWithFormat:@"วางไฟล์เกมใหม่ไม่ได้: %@",merr.localizedDescription];
    if(hadDest)[fm moveItemAtPath:backup toPath:dest error:nil];
    [fm removeItemAtPath:tmp error:nil];}
   if(!err){
    ok=YES;
    [fm removeItemAtPath:backup error:nil];
    LogLine([NSString stringWithFormat:@"import: swapped in %@ (%llu bytes)",dest.lastPathComponent,srcSize]);
    // Remove other game candidates so FindISO can never pick a stale
    // rom.img over the file Jo just imported.
    for(NSString*f in [fm contentsOfDirectoryAtPath:Docs() error:nil]){
     NSString*fl=f.lowercaseString;
     if(([fl hasSuffix:@".iso"]||[fl hasSuffix:@".img"])&&
        ![f isEqualToString:dest.lastPathComponent]){
      LogLine([NSString stringWithFormat:@"import: removing other game file %@",f]);
      [fm removeItemAtPath:[Docs() stringByAppendingPathComponent:f] error:nil];}}
    // A different-sized game means the extracted assets are stale:
    // drop the install marker so Play re-extracts from the new file.
    if(prevSize&&prevSize!=srcSize){
     NSString*marker=[[Docs() stringByAppendingPathComponent:@"assets"]
      stringByAppendingPathComponent:@".ufc3-installed"];
     [fm removeItemAtPath:marker error:nil];
     LogLine(@"import: game size changed, install marker removed for re-extract");}}}
  if(bgTask!=UIBackgroundTaskInvalid){
   [UIApplication.sharedApplication endBackgroundTask:bgTask];
   bgTask=UIBackgroundTaskInvalid;}
  LogLine([NSString stringWithFormat:@"import: finished ok=%d error=%@",ok,err?:@"(none)"]);
  dispatch_async(dispatch_get_main_queue(),^{
   g_importing=NO;
   self.importProgress.hidden=YES;self.importBtn.enabled=YES;
   if(ok)[self refresh];
   else{self.status.text=[NSString stringWithFormat:@"นำเข้าไฟล์เกมไม่สำเร็จ\n%@",
     err?:@"ไฟล์อาจเสียหายหรือพื้นที่เต็ม"];
    self.playBtn.enabled=FindISO()!=nil;
    self.playBtn.alpha=self.playBtn.enabled?1:.45;}});});}
-(void)shareItems:(NSArray*)items{
 [self presentViewController:[[UIActivityViewController alloc]
  initWithActivityItems:items applicationActivities:nil] animated:YES completion:nil];}
-(void)shareLog{
 NSMutableArray*items=[NSMutableArray array];
 for(NSString*f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:Docs() error:nil])
  if([f hasSuffix:@".log"])[items addObject:[NSURL fileURLWithPath:[Docs() stringByAppendingPathComponent:f]]];
 NSString*logsDir=[Docs() stringByAppendingPathComponent:@"logs"];
 for(NSString*f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:logsDir error:nil])
  if([f hasSuffix:@".log"])[items addObject:[NSURL fileURLWithPath:[logsDir stringByAppendingPathComponent:f]]];
 if(!items.count)[items addObject:@"ยังไม่มีไฟล์ log"];
 [self shareItems:items];}
-(void)backupSave{
 NSMutableArray*items=[NSMutableArray array];
 for(NSString*f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:Docs() error:nil]){
  NSString*low=f.lowercaseString;
  if([low hasSuffix:@".sav"]||[low hasSuffix:@".dat"]||[low hasSuffix:@".bin"])
   [items addObject:[NSURL fileURLWithPath:[Docs() stringByAppendingPathComponent:f]]];}
 if(!items.count)[items addObject:@"ยังไม่มีไฟล์เซฟ"];
 [self shareItems:items];}
-(void)play{
 if(g_importing){LogLine(@"play: ignored, ISO import in progress");
  self.status.text=@"กำลังนำเข้าไฟล์เกม\nรอให้เสร็จก่อนกดเล่น";return;}
 static BOOL g_playing=NO; if(g_playing){LogLine(@"play: ignored, already in progress");return;} g_playing=YES;
 LogLine(@"play: pressed");
 NSString*iso=FindISO(); NSString*assets=[Docs() stringByAppendingPathComponent:@"assets"];
 NSString*xex=[assets stringByAppendingPathComponent:@"default.xex"];
 NSString*marker=[assets stringByAppendingPathComponent:@".ufc3-installed"];
 NSFileManager*fm=NSFileManager.defaultManager;
 NSString*markerText=[NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
 long markerFiles=0; unsigned long long markerIsoSize=0;
 if(markerText){
  sscanf(markerText.UTF8String,"files=%ld",&markerFiles);
  const char*mp=strstr(markerText.UTF8String,"isoSize=");
  if(mp)sscanf(mp,"isoSize=%llu",&markerIsoSize);}
 unsigned long long curIsoSize=iso?
  [fm attributesOfItemAtPath:[Docs() stringByAppendingPathComponent:iso] error:nil].fileSize:0;
 // Build 43: assets must come from THIS disc. A marker without isoSize
 // (Build 42 and older) or with a different size means re-extract, so
 // swapping original <-> Reborn can never silently play stale assets.
 BOOL sameDisc=!iso||markerIsoSize==curIsoSize||
  (!markerIsoSize&&curIsoSize<=16ULL*1024*1024*1024);
 BOOL installed=sameDisc&&markerFiles>=4000&&[fm attributesOfItemAtPath:xex error:nil].fileSize>1024*1024&&[fm fileExistsAtPath:[assets stringByAppendingPathComponent:@"DAT/ytx/EN"]];
 LogLine([NSString stringWithFormat:@"play: markerFiles=%ld markerIsoSize=%llu curIsoSize=%llu sameDisc=%d",
  markerFiles,markerIsoSize,curIsoSize,sameDisc]);
 LogLine([NSString stringWithFormat:@"play: iso=%@ installed=%d xexExists=%d",
  iso?:@"(none)",installed,[fm fileExistsAtPath:xex]]);
 if(!installed){
  if(!iso){
   self.status.text=@"ยังไม่มีไฟล์เกม\nเลือกไฟล์ ISO เพื่อเริ่มเล่น";
   LogLine(@"play: no ISO, abort");g_playing=NO;return;}
  self.status.text=@"กำลังติดตั้งไฟล์เกมครั้งแรก\nรอสักครู่ อย่าปิดแอป"; self.playBtn.enabled=NO;
  self.importProgress.hidden=NO;self.importProgress.progress=0;
  __unsafe_unretained typeof(self)weakSelf=self;
  // Build 44 crash fix: MRC file, block literal assigned to a
  // global stays on the STACK and dangles after -play returns;
  // first progress callback crashed Build 43 instantly on Play.
  if(g_installProgress){Block_release(g_installProgress);g_installProgress=nil;}
  g_installProgress=Block_copy(^(float frac){
   weakSelf.importProgress.progress=frac;
   weakSelf.status.text=[NSString stringWithFormat:
    @"กำลังแตกไฟล์เกม %d%%\nอย่าปิดแอป",(int)(frac*100)];});
  NSString*isoPath=[Docs() stringByAppendingPathComponent:iso];
  __block UIBackgroundTaskIdentifier installBg=
   [UIApplication.sharedApplication beginBackgroundTaskWithName:@"ufc3-install"
    expirationHandler:^{LogLine(@"play: install background time expired");}];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
   BOOL ok=NO; NSString*err=nil;
   @try{ok=InstallGame(isoPath,assets);err=g_installError;}
   @catch(NSException*e){ok=NO;err=e.reason;
    LogLine([NSString stringWithFormat:@"play: install exception %@",e.reason]);}
   if(g_installProgress){Block_release(g_installProgress);g_installProgress=nil;}
   if(installBg!=UIBackgroundTaskInvalid){
    [UIApplication.sharedApplication endBackgroundTask:installBg];
    installBg=UIBackgroundTaskInvalid;}
   dispatch_async(dispatch_get_main_queue(),^{
    self.importProgress.hidden=YES;
    if(ok){LogLine(@"play: install ok, continuing to engine");g_playing=NO;[self play];}
    else{
     self.status.text=[NSString stringWithFormat:@"ติดตั้งไฟล์เกมไม่สำเร็จ\n%@",
      err?:@"ไฟล์ ISO อาจไม่ถูกต้อง"];
     self.playBtn.enabled=YES;g_playing=NO;
     LogLine([NSString stringWithFormat:@"play: install failed: %@",err]);}});});
  return;}
 // Installed: apply the enabled mod set + write config off the main
 // thread, then hand over to the engine. Any failure is shown, never
 // a silent crash.
 self.status.text=@"กำลังเตรียมเกมและมอด\nรอสักครู่"; self.playBtn.enabled=NO;
 NSString*isoNameForMods=iso;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  NSString*err=nil;
  @try{
   // Build 41 mod manager runs on EVERY Play: pending zips extract,
   // previous set restores from pristine backups, enabled mods apply
   // in order (later wins). Unchanged sets skip the re-copy.
   NSString*isoPath=nil;
   if(isoNameForMods){
    NSString*cand=[Docs() stringByAppendingPathComponent:isoNameForMods];
    if([fm fileExistsAtPath:cand])isoPath=cand;}
   if(!ApplyAllMods(assets,isoPath))
    LogLine(@"play: WARNING some mod files failed (see mods: lines above)");
   NSString*escaped=[[assets stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   NSString*escUser=[[ [Docs() stringByAppendingPathComponent:@"user"]
    stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   NSString*escCache=[[ [Docs() stringByAppendingPathComponent:@"cache"]
    stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   // name "ufc3"). user_data_root/cache_path MUST be here or in env:
   // otherwise OnConfigurePaths falls back to the read-only app bundle.
   int vw=(g_res*16/9)&~1; if(vw<640)vw=640; int vh=g_res<480?480:g_res;
   // Build 39: minimal toml only. All graphics settings go via env
   // (ApplyEnvironment after launcher), so a strict toml parser or a
   // wrong-typed value can never black-screen the handover.
   NSString*toml=[NSString stringWithFormat:
    @"game_data_root = \"%@\"\nuser_data_root = \"%@\"\ncache_path = \"%@\"\ngpu_backend = \"vulkan\"\nfullscreen = true\n",
    escaped,escUser,escCache];
   NSError*werr=nil;
   NSString*tomlPath=[Docs() stringByAppendingPathComponent:@"ufc3.toml"];
   if(![toml writeToFile:tomlPath atomically:YES encoding:NSUTF8StringEncoding error:&werr])
    err=[NSString stringWithFormat:@"เขียนไฟล์ตั้งค่าไม่ได้: %@",werr.localizedDescription];
   else LogLine([NSString stringWithFormat:@"play: ufc3.toml written: %@",toml]);
   // Also point cwd + env at Documents so the engine finds ufc3.toml
   // regardless of which search path it uses.
   [[NSFileManager defaultManager]changeCurrentDirectoryPath:Docs()];
   setenv("REX_GAME_DATA_ROOT",assets.UTF8String,1);
   setenv("REX_USER_DATA_ROOT",[[Docs() stringByAppendingPathComponent:@"user"] UTF8String],1);
   setenv("REX_CACHE_PATH",[[Docs() stringByAppendingPathComponent:@"cache"] UTF8String],1);
   setenv("REX_GPU_BACKEND","vulkan",1);
  }@catch(NSException*e){err=e.reason;
   LogLine([NSString stringWithFormat:@"play: prepare exception %@",e.reason]);}
  dispatch_async(dispatch_get_main_queue(),^{
   if(err){
    self.status.text=[NSString stringWithFormat:@"เตรียมเกมไม่สำเร็จ\n%@",err];
    self.playBtn.enabled=YES;g_playing=NO;return;}
   [self startEngine];});});}
-(void)startEngine{
 LogLine(@"play: handing over to engine");
 if(@available(iOS 16.0,*)){
  [g_win.windowScene requestGeometryUpdateWithPreferences:
   [[UIWindowSceneGeometryPreferencesIOS alloc]
    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape] errorHandler:nil];}
 [UIViewController attemptRotationToDeviceOrientation];
 // Build 39 black-screen fix: fully detach the launcher window from
 // the scene and resign key status BEFORE SDL creates its window.
 // A hidden Alert-level key window can leave SDL's Metal view
 // unpresented (black screen, game running underneath).
 [g_win resignKeyWindow];
 g_win.hidden=YES;g_win.rootViewController=nil;
 g_win.windowScene=nil;g_win=nil;
 LogLine(@"play: launcher window detached from scene");
 // Build 39: all menu settings -> real cvars via env (see ApplySettingsEnv).
 ApplySettingsEnv();
 NSString*cache=[Docs() stringByAppendingPathComponent:@"cache"];
 [[NSFileManager defaultManager]createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil];
 setenv("UFC3_CACHE_DIR",cache.UTF8String,1);
 setenv("REX_CACHE_PATH",cache.UTF8String,1);
 setenv("XDG_CACHE_HOME",cache.UTF8String,1);
 setenv("MVK_CONFIG_LOG_LEVEL","1",1);
 LogLine([NSString stringWithFormat:@"play: env set fps=%d res=%d scale=%d aniso=%d vsync=%d fxaa=%d msaa=%d letterbox=%d safe=%d mute=%d rumble=%d thai=%d, signalling engine start",g_fps,g_res,g_drawScale,g_aniso,g_vsync,g_fxaa,g_msaa,g_letterbox,g_safeArea,g_mute,g_rumble,g_thai]);
 // Let UIKit finish removing the launcher window, then release the
 // engine. The main runloop is being pumped in ufc_launcher_wait, so
 // this delayed block runs while the engine thread still waits.
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.5*NSEC_PER_SEC)),
  dispatch_get_main_queue(),^{
   LogLine(@"play: signalling engine after window teardown");
   g_done=YES;if(g_sem)dispatch_semaphore_signal(g_sem);});}
@end

extern "C" void ufc_launcher_wait(void){
 if(g_started)return;g_started=YES;EnsureFolders();g_sem=dispatch_semaphore_create(0);
 dispatch_async(dispatch_get_main_queue(),^{
  UIWindowScene*scene=nil;
  for(UIScene*sc in UIApplication.sharedApplication.connectedScenes)
   if([sc isKindOfClass:UIWindowScene.class])scene=(UIWindowScene*)sc;
  if(!scene){g_done=YES;dispatch_semaphore_signal(g_sem);return;}
  g_win=[[UIWindow alloc]initWithWindowScene:scene];
  g_win.frame=scene.coordinateSpace.bounds;
  g_win.backgroundColor=[UIColor colorWithRed:.05 green:.05 blue:.06 alpha:1];
  g_win.windowLevel=UIWindowLevelNormal;
  UFCLauncherVC*vc=[UFCLauncherVC new];
  vc.view.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
  vc.view.frame=g_win.bounds;
  g_win.rootViewController=vc;
  [g_win makeKeyAndVisible];
  [vc forceLandscape];});
 if([NSThread isMainThread]){
  while(!g_done){[[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
   beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];}}
 else{dispatch_semaphore_wait(g_sem,DISPATCH_TIME_FOREVER);}}
