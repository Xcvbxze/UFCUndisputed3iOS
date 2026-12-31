#import <UIKit/UIKit.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
static dispatch_semaphore_t g_sem; static UIWindow* g_win; static BOOL g_started=NO; static BOOL g_done=NO; static int g_fps=60; static int g_res=512;
// Build 36: every menu row maps to a real SDK cvar (env REX_<CVAR>, applied
// by ApplyEnvironment after ufc_launcher_wait returns) or a real launcher
// action. Rows with no engine support were removed, not faked.
static int g_vsync=0,g_fxaa=0,g_msaa=1,g_letterbox=1,g_safeArea=100,g_dither=0;
static int g_mute=0,g_rumble=1,g_fpsCounter=0,g_thai=1;
static int g_asyncShader=1,g_storeShaders=1,g_skipIncomplete=1,g_depthConvert=0;
static BOOL g_settingsLoaded=NO;
static void LoadSettings(void){
 if(g_settingsLoaded)return; g_settingsLoaded=YES;
 NSUserDefaults*d=NSUserDefaults.standardUserDefaults;
 if(![d objectForKey:@"ufc36_saved"])return;
 g_fps=(int)[d integerForKey:@"ufc36_fps"]; g_res=(int)[d integerForKey:@"ufc36_res"];
 g_vsync=(int)[d integerForKey:@"ufc36_vsync"]; g_fxaa=(int)[d integerForKey:@"ufc36_fxaa"];
 g_msaa=(int)[d integerForKey:@"ufc36_msaa"]; g_letterbox=(int)[d integerForKey:@"ufc36_letterbox"];
 g_safeArea=(int)[d integerForKey:@"ufc36_safe"]; g_dither=(int)[d integerForKey:@"ufc36_dither"];
 g_mute=(int)[d integerForKey:@"ufc36_mute"]; g_rumble=(int)[d integerForKey:@"ufc36_rumble"];
 g_fpsCounter=(int)[d integerForKey:@"ufc36_fpscounter"]; g_thai=(int)[d integerForKey:@"ufc36_thai"];
 g_asyncShader=(int)[d integerForKey:@"ufc36_async"]; g_storeShaders=(int)[d integerForKey:@"ufc36_store"];
 g_skipIncomplete=(int)[d integerForKey:@"ufc36_skip"]; g_depthConvert=(int)[d integerForKey:@"ufc36_depth"];
 if(g_fps<20||g_fps>60)g_fps=60; if(g_res<448||g_res>720)g_res=512;
 if(g_safeArea<60||g_safeArea>100)g_safeArea=100;}
static void SaveSettings(void){
 NSUserDefaults*d=NSUserDefaults.standardUserDefaults;
 [d setBool:YES forKey:@"ufc36_saved"];
 [d setInteger:g_fps forKey:@"ufc36_fps"];[d setInteger:g_res forKey:@"ufc36_res"];
 [d setInteger:g_vsync forKey:@"ufc36_vsync"];[d setInteger:g_fxaa forKey:@"ufc36_fxaa"];
 [d setInteger:g_msaa forKey:@"ufc36_msaa"];[d setInteger:g_letterbox forKey:@"ufc36_letterbox"];
 [d setInteger:g_safeArea forKey:@"ufc36_safe"];[d setInteger:g_dither forKey:@"ufc36_dither"];
 [d setInteger:g_mute forKey:@"ufc36_mute"];[d setInteger:g_rumble forKey:@"ufc36_rumble"];
 [d setInteger:g_fpsCounter forKey:@"ufc36_fpscounter"];[d setInteger:g_thai forKey:@"ufc36_thai"];
 [d setInteger:g_asyncShader forKey:@"ufc36_async"];[d setInteger:g_storeShaders forKey:@"ufc36_store"];
 [d setInteger:g_skipIncomplete forKey:@"ufc36_skip"];[d setInteger:g_depthConvert forKey:@"ufc36_depth"];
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
 SetEnvInt("REX_VIDEO_MODE_WIDTH",w);
 SetEnvInt("REX_VIDEO_MODE_HEIGHT",h);
 // Guest video-mode refresh rate (Hz). This paces guest vblank; it is
 // not a hard host frame cap, and the menu says so.
 SetEnvInt("REX_VIDEO_MODE_REFRESH_RATE",g_fps);
 SetEnvInt("REX_VSYNC",g_vsync);
 setenv("REX_SWAP_POST_EFFECT",g_fxaa==2?"fxaa_extreme":(g_fxaa==1?"fxaa":"none"),1);
 SetEnvInt("REX_NATIVE_2X_MSAA",g_msaa);
 SetEnvInt("REX_PRESENT_LETTERBOX",g_letterbox);
 SetEnvInt("REX_PRESENT_SAFE_AREA_X",g_safeArea);
 SetEnvInt("REX_PRESENT_SAFE_AREA_Y",g_safeArea);
 SetEnvInt("REX_PRESENT_ALLOW_OVERSCAN_CUTOFF",g_safeArea<100?1:0);
 SetEnvInt("REX_PRESENT_DITHER",g_dither);
 setenv("REX_PRESENT_EFFECT","bilinear",1); // only effect in this build
 SetEnvInt("REX_AUDIO_MUTE",g_mute);
 SetEnvInt("REX_HID_RUMBLE_ENABLED",g_rumble);
 SetEnvInt("REX_SHOW_FPS_COUNTER",g_fpsCounter);
 SetEnvInt("REX_ASYNC_SHADER_COMPILATION",g_asyncShader);
 SetEnvInt("REX_STORE_SHADERS",g_storeShaders);
 SetEnvInt("REX_VULKAN_ASYNC_SKIP_INCOMPLETE_FRAMES",g_skipIncomplete);
 SetEnvInt("REX_DEPTH_FLOAT24_CONVERT_IN_PIXEL_SHADER",g_depthConvert);
 setenv("REX_GPU_BACKEND","vulkan",1);}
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
 // Build 36 settings + anti-stutter, set at launch (before any engine thread starts):
 // persistent shader cache in Documents, async shader compile, vsync off
 // (frame limit still paces), MoltenVK fast paths, quiet MoltenVK logging.
 setenv("UFC3_CACHE_DIR",cache.UTF8String,1);
 // Real cvar env names are REX_<CVAR> (cvar.cpp FlagNameToEnvVar) and
 // ApplyEnvironment runs AFTER ufc_launcher_wait returns, so these land.
 // REX_USER_DATA_ROOT is critical: without it OnConfigurePaths points
 // user_data_root at <app bundle>/userdata, which is read-only on iOS.
 setenv("REX_CACHE_PATH",cache.UTF8String,1);
 setenv("REX_USER_DATA_ROOT",user.UTF8String,1);
 setenv("REX_MODS_ROOT",mods.UTF8String,1);
 setenv("REX_GPU_BACKEND","vulkan",1);
 setenv("XDG_CACHE_HOME",cache.UTF8String,1);
 ApplySettingsEnv();
 setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS","0",1);
 setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS","1",1);
 setenv("MVK_CONFIG_FAST_MATH_ENABLED","1",1);
 setenv("MVK_CONFIG_RESUME_LOST_DEVICE","1",1);
 setenv("MVK_CONFIG_LOG_LEVEL","0",1);
 NSDateFormatter*df=[NSDateFormatter new];
 df.dateFormat=@"yyyy-MM-dd HH:mm:ss";
 NSString*iso=FindISO();
 unsigned long long isoSize=0;
 if(iso)isoSize=[fm attributesOfItemAtPath:[Docs() stringByAppendingPathComponent:iso] error:nil].fileSize;
 NSString*line=[NSString stringWithFormat:@"[%@] UFC 3 build 36 launch | device=%@ iOS=%@ | iso=%@ (%llu bytes) | docs=%@\n",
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

static NSString* ModsInfo(void){
 NSString*full=[Docs() stringByAppendingPathComponent:@"mods"];
 [[NSFileManager defaultManager] createDirectoryAtPath:full withIntermediateDirectories:YES attributes:nil error:nil];
 setenv("UFC3_MODS_DIR",full.UTF8String,1);setenv("MODS_DIR",full.UTF8String,1);
 NSArray*files=[[NSFileManager defaultManager] contentsOfDirectoryAtPath:full error:nil];
 NSLog(@"[UFC3] mods=%@ files=%@",full,files);
 return [NSString stringWithFormat:@"mods (%lu ไฟล์)",(unsigned long)files.count];
}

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
  [h seekToEndOfFile];[h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];[h closeFile];
  NSLog(@"[UFC3] %@",msg);
 }@catch(NSException*e){NSLog(@"[UFC3] log failed: %@",e.reason);}}
static uint32_t Rd32(NSData*d,NSUInteger o){
 if(o+4>d.length)return 0;
 uint32_t v; [d getBytes:&v range:NSMakeRange(o,4)]; return v;}
static BOOL ExtractEntry(NSData*dir,NSUInteger off,NSString*dest,int depth);
static BOOL ExtractDir(uint32_t sector,uint32_t size,NSString*dest,int depth){
 if(depth>32||size==0||size>64*1024*1024){g_installError=@"โครงสร้างไฟล์ ISO ผิดปกติ";return NO;}
 uint64_t pos=g_base+(uint64_t)sector*2048;
 if(pos+size>g_isoSize){g_installError=@"ไฟล์ ISO ไม่ครบหรือเสียหาย";return NO;}
 NSData*dir=nil;
 @try{[g_iso seekToFileOffset:pos];dir=[g_iso readDataOfLength:size];}
 @catch(NSException*e){g_installError=[NSString stringWithFormat:@"อ่าน ISO ไม่ได้: %@",e.reason];return NO;}
 if(dir.length<size){g_installError=@"อ่าน ISO ไม่ครบ ไฟล์อาจเสียหาย";return NO;}
 if(dir.length<14)return YES;
 return ExtractEntry(dir,0,dest,depth);}
static BOOL ExtractEntry(NSData*dir,NSUInteger off,NSString*dest,int depth){
 @autoreleasepool{
 if(depth>64)return YES;
 if(off+14>dir.length)return YES;
 uint16_t left,right; [dir getBytes:&left range:NSMakeRange(off,2)];
 [dir getBytes:&right range:NSMakeRange(off+2,2)];
 if(left==0xFFFF&&right==0xFFFF)return YES;
 if(left&&(NSUInteger)left*4!=off)
  if(!ExtractEntry(dir,left*4,dest,depth+1))return NO;
 uint32_t sec=Rd32(dir,off+4), sz=Rd32(dir,off+8);
 uint8_t attr,nlen; [dir getBytes:&attr range:NSMakeRange(off+12,1)];
 [dir getBytes:&nlen range:NSMakeRange(off+13,1)];
 if(nlen==0||off+14+nlen>dir.length)return YES;
 NSString*name=[[NSString alloc]initWithData:[dir subdataWithRange:NSMakeRange(off+14,nlen)] encoding:NSUTF8StringEncoding];
 if(!name.length||[name isEqualToString:@"."]||[name isEqualToString:@".."]||
    [name rangeOfString:@"/"].location!=NSNotFound){
  if(right&&(NSUInteger)right*4!=off)return ExtractEntry(dir,right*4,dest,depth+1);
  return YES;}
 NSString*path=[dest stringByAppendingPathComponent:name];
 NSFileManager*fm=NSFileManager.defaultManager;
 if(attr&0x10){
  [fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
  if(sz&&!ExtractDir(sec,sz,path,depth+1))return NO;}
 else{
  uint64_t pos=g_base+(uint64_t)sec*2048;
  if(pos+sz>g_isoSize){g_installError=[NSString stringWithFormat:@"ไฟล์ %@ ใน ISO ไม่ครบ",name];return NO;}
  [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
  if(![fm createFileAtPath:path contents:nil attributes:nil]){
   g_installError=[NSString stringWithFormat:@"สร้างไฟล์ %@ ไม่ได้ พื้นที่อาจเต็ม",name];return NO;}
  NSFileHandle*out=[NSFileHandle fileHandleForWritingAtPath:path];
  if(!out){g_installError=[NSString stringWithFormat:@"เปิดไฟล์ %@ ไม่ได้",name];return NO;}
  uint32_t remain=sz; BOOL ok=YES;
  @try{
   [g_iso seekToFileOffset:pos];
   while(remain){
    @autoreleasepool{
     uint32_t chunk=MIN(remain,1<<20);
     NSData*data=[g_iso readDataOfLength:chunk];
     if(data.length==0){ok=NO;break;}
     [out writeData:data];
     remain-=(uint32_t)data.length;}}}
  @catch(NSException*e){
   ok=NO;g_installError=[NSString stringWithFormat:@"เขียนไฟล์ %@ ไม่ได้: %@ (พื้นที่เครื่องอาจเต็ม)",name,e.reason];}
  @try{[out closeFile];}@catch(NSException*e){}
  if(!ok){if(!g_installError)g_installError=[NSString stringWithFormat:@"อ่านไฟล์ %@ จาก ISO ไม่ครบ",name];return NO;}
  g_files++;
  if(g_files%500==0)LogLine([NSString stringWithFormat:@"extract progress: %ld files",g_files]);}
 if(right&&(NSUInteger)right*4!=off)return ExtractEntry(dir,right*4,dest,depth+1);
 return YES;}}
static BOOL InstallGame(NSString*isoPath,NSString*assets){
 g_installError=nil;
 LogLine([NSString stringWithFormat:@"install: start iso=%@",isoPath]);
 NSFileManager*fm=NSFileManager.defaultManager;
 NSDictionary*attrs=[fm attributesOfItemAtPath:isoPath error:nil];
 g_isoSize=attrs.fileSize;
 LogLine([NSString stringWithFormat:@"install: iso size=%llu bytes",g_isoSize]);
 if(g_isoSize<100*1024*1024){g_installError=@"ไฟล์ ISO เล็กผิดปกติ อาจไม่ใช่ไฟล์เกม";return NO;}
 // Extracted game is ~6.5 GB; refuse early instead of dying mid-write.
 NSDictionary*fs=[fm attributesOfFileSystemForPath:Docs() error:nil];
 unsigned long long freeSpace=[fs[NSFileSystemFreeSize] unsignedLongLongValue];
 LogLine([NSString stringWithFormat:@"install: free space=%llu bytes",freeSpace]);
 if(freeSpace<7ULL*1024*1024*1024){
  g_installError=[NSString stringWithFormat:@"พื้นที่เครื่องเหลือ %.1f GB ต้องใช้อย่างน้อย 7 GB สำหรับแตกไฟล์เกม",
   freeSpace/1073741824.0];return NO;}
 g_iso=[NSFileHandle fileHandleForReadingAtPath:isoPath];
 if(!g_iso){g_installError=@"เปิดไฟล์ ISO ไม่ได้";return NO;}
 uint64_t bases[]={0xFD90000,0,0x2080000,0x18300000};
 for(int i=0;i<4;i++){
  if(bases[i]+33ULL*2048>g_isoSize)continue;
  NSData*h=nil;
  @try{[g_iso seekToFileOffset:bases[i]+32*2048];h=[g_iso readDataOfLength:2048];}
  @catch(NSException*e){continue;}
  if(h.length>=28&&memcmp(h.bytes,"MICROSOFT*XBOX*MEDIA",20)==0){
   g_base=bases[i]; g_files=0;
   LogLine([NSString stringWithFormat:@"install: XDVDFS header found base=0x%llx root sector=%u size=%u",
    g_base,Rd32(h,20),Rd32(h,24)]);
   [fm createDirectoryAtPath:assets withIntermediateDirectories:YES attributes:nil error:nil];
   BOOL ok=ExtractDir(Rd32(h,20),Rd32(h,24),assets,0);
   @try{[g_iso closeFile];}@catch(NSException*e){}
   g_iso=nil;
   NSString*xex=[assets stringByAppendingPathComponent:@"default.xex"];
   unsigned long long xexSize=[fm attributesOfItemAtPath:xex error:nil].fileSize;
   LogLine([NSString stringWithFormat:@"install: extract done ok=%d files=%ld default.xex=%llu bytes error=%@",
    ok,g_files,xexSize,g_installError?:@"(none)"]);
   if(!ok)return NO;
   if(xexSize==0){g_installError=@"แตกไฟล์แล้วไม่พบ default.xex ไฟล์ ISO อาจไม่ใช่เกมนี้";return NO;}
   if(g_files<100){g_installError=@"แตกไฟล์ได้น้อยผิดปกติ ไฟล์ ISO อาจเสียหาย";return NO;}
   // Completion marker: distinguishes a finished install from a partial
   // one left behind by a crash, so Play never hands the engine half a game.
   NSString*marker=[assets stringByAppendingPathComponent:@".ufc3-installed"];
   [[NSString stringWithFormat:@"files=%ld\n",g_files]
    writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
   return YES;}}
 @try{[g_iso closeFile];}@catch(NSException*e){}
 g_iso=nil;
 g_installError=@"ไม่พบโครงสร้างเกม Xbox 360 ในไฟล์ ISO นี้";
 LogLine(@"install: no XDVDFS header found");
 return NO;}
static NSString* ResolveModsRoot(NSString*mods){
 NSFileManager*fm=NSFileManager.defaultManager;
 // Correct layout is Documents/mods/DAT/... . If the user unzipped one
 // level too deep (mods/mods/DAT) use the inner folder instead of
 // silently overlaying nothing useful.
 if([fm fileExistsAtPath:[mods stringByAppendingPathComponent:@"DAT"]])return mods;
 NSString*nested=[mods stringByAppendingPathComponent:@"mods"];
 if([fm fileExistsAtPath:[nested stringByAppendingPathComponent:@"DAT"]]){
  LogLine(@"mods: found nested mods/mods, using inner folder");return nested;}
 return mods;}
static BOOL OverlayMods(NSString*modsIn,NSString*assets){
 NSFileManager*fm=NSFileManager.defaultManager;
 NSString*mods=ResolveModsRoot(modsIn);
 long copied=0,failed=0,verified=0,skipped=0;
 for(NSString*rel in [fm enumeratorAtPath:mods]){
  @autoreleasepool{
  NSString*base=rel.lastPathComponent.lowercaseString;
  if([base isEqualToString:@"ufc3.env"]||[base isEqualToString:@"readme.txt"]||
     [base isEqualToString:@".ds_store"]){skipped++;continue;}
  NSString*src=[mods stringByAppendingPathComponent:rel];
  NSString*dst=[assets stringByAppendingPathComponent:rel];
  BOOL isDir; if(![fm fileExistsAtPath:src isDirectory:&isDir])continue;
  if(isDir)[fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
  else{
   [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
   // Copy to a temp file first, then swap: a failed copy must never
   // delete the original game file and leave a hole in assets/.
   NSString*tmp=[dst stringByAppendingString:@".ufc3tmp"];
   [fm removeItemAtPath:tmp error:nil];
   NSError*err=nil;
   if([fm copyItemAtPath:src toPath:tmp error:&err]){
    [fm removeItemAtPath:dst error:nil];
    if([fm moveItemAtPath:tmp toPath:dst error:&err]){
     copied++;
     unsigned long long ss=[fm attributesOfItemAtPath:src error:nil].fileSize;
     unsigned long long ds=[fm attributesOfItemAtPath:dst error:nil].fileSize;
     if(ss==ds&&ds>0)verified++;
     else{failed++;LogLine([NSString stringWithFormat:@"mods: size mismatch %@ src=%llu dst=%llu",rel,ss,ds]);}}
    else{failed++;[fm removeItemAtPath:tmp error:nil];
     LogLine([NSString stringWithFormat:@"mods: replace failed %@ (%@)",rel,err.localizedDescription]);}}
   else{failed++;LogLine([NSString stringWithFormat:@"mods: copy failed %@ (%@)",rel,err.localizedDescription]);}}}}
 // Sentinel check: prove the Thai files really landed in assets/.
 NSString*ytx=[assets stringByAppendingPathComponent:@"DAT/ytx/EN"];
 NSString*fonts=[assets stringByAppendingPathComponent:@"DAT/fonts"];
 long ytxCount=0,fontCount=0;
 for(NSString*f in [fm contentsOfDirectoryAtPath:ytx error:nil])
  if([f.lowercaseString hasSuffix:@".ytx"])ytxCount++;
 for(NSString*f in [fm contentsOfDirectoryAtPath:fonts error:nil])
  if([f.lowercaseString hasSuffix:@".xpr"])fontCount++;
 LogLine([NSString stringWithFormat:@"mods: overlaid %ld files (%ld verified, %ld failed, %ld skipped) from %@ | assets DAT/ytx/EN=%ld .ytx, DAT/fonts=%ld .xpr",
  copied,verified,failed,skipped,mods,ytxCount,fontCount]);
 return failed==0&&copied>0;}
@interface UFCLauncherVC:UIViewController<UIDocumentPickerDelegate>
@property(nonatomic,strong)UILabel*status,*modsValue;
@property(nonatomic,strong)UIButton*playBtn;
@property(nonatomic,strong)NSMutableArray<UIButton*>*fpsBtns,*resBtns,*presetBtns,*tabBtns;
@property(nonatomic,strong)NSMutableArray<UIStackView*>*tabStacks;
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
 [self setNeedsStatusBarAppearanceUpdate];[self forceLandscape];[self refresh];}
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
 else if([k isEqualToString:@"letterbox"])g_letterbox=v;
 else if([k isEqualToString:@"safe"])g_safeArea=v;
 else if([k isEqualToString:@"thai"])g_thai=v;
 SaveSettings();}
-(void)switchTap:(UISwitch*)sw{
 NSString*k=sw.accessibilityIdentifier; int v=sw.on?1:0;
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
 NSString*iso=FindISO();
 self.status.text=iso?[NSString stringWithFormat:@"เครื่องเย็น พร้อมเล่น\nไฟล์เกม: %@",iso]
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
 UILabel*ver=[self lab:@"เวอร์ชัน 1.5 build 36" s:13 b:NO col:C(.82,.70,.72,1)];
 self.status=[self lab:@"" s:13 b:NO col:C(.90,.82,.84,1)];
 self.status.numberOfLines=2;self.status.lineBreakMode=NSLineBreakByTruncatingMiddle;
 UIButton*sel=[self btn:@"นำเข้า ISO" s:14];
 [sel addTarget:self action:@selector(selectISO) forControlEvents:UIControlEventTouchUpInside];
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
 for(UIView*v in @[icon,title,ver,self.status,sel,credit,self.playBtn,bottom])[left addSubview:v];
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
 for(NSString*t in @[@"ภาพ",@"เสียงและจอย",@"ทั่วไป",@"ขั้นสูง"]){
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
 UIStackView*fps=[self segment:@[@"20",@"24",@"30",@"60"] tags:@[@20,@24,@30,@60] width:230 selected:(g_fps==20?0:(g_fps==24?1:(g_fps==30?2:3)))];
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
  @[@[@"เฟรมเรตเกม",@"ตั้งอัตรารีเฟรชของเครื่องเกมจำลอง 60 ลื่นกว่าแต่ร้อนเร็ว",fps],
    @[@"ความละเอียดฉาก",@"มีผลกับความลื่นมากที่สุด ยิ่งต่ำยิ่งลื่นและเย็น แต่ฉากเบลอขึ้น",res],
    @[@"ซิงก์จอ",@"รอจอวาดเสร็จก่อนส่งเฟรมใหม่ ภาพไม่ฉีกแต่หน่วงขึ้นเล็กน้อย",[self sw:g_vsync key:@"vsync"]],
    @[@"ลดรอยหยัก FXAA",@"ขอบวัตถุเรียบขึ้น แต่ภาพนุ่มลงเล็กน้อย",[self segment:@[@"ปิด",@"FXAA",@"FXAA สูง"] tags:@[@0,@1,@2] width:240 selected:g_fxaa key:@"fxaa"]],
    @[@"ลดรอยหยัก MSAA 2x",@"ขอบในฉากเรียบขึ้นแบบดั้งเดิมของเครื่องเกม ปิดแล้วลื่นขึ้น",[self sw:g_msaa key:@"msaa"]],
    @[@"สัดส่วนภาพ",@"16:9 คือสัดส่วนจริงของเกม เต็มจอจะยืดภาพออกด้านข้าง",[self segment:@[@"16:9",@"ยืดเต็มจอ"] tags:@[@1,@0] width:180 selected:(g_letterbox?0:1) key:@"letterbox"]],
    @[@"ขอบภาพปลอดภัย",@"ต่ำกว่า 100% เกมยอมตัดขอบภาพทิ้งแทนแถบดำ",[self segment:@[@"80%",@"90%",@"100%"] tags:@[@80,@90,@100] width:220 selected:(g_safeArea<=80?0:(g_safeArea<=90?1:2)) key:@"safe"]],
    @[@"เกลี่ยสีภาพ",@"ลดแถบสีเป็นชั้น ๆ ในฉากมืด",[self sw:g_dither key:@"dither"]],
    @[@"แสดงตัวเลข FPS",@"โชว์เฟรมเรตจริงมุมจอตอนเล่น",[self sw:g_fpsCounter key:@"fpscounter"]]],
  @[@[@"ปิดเสียงเกม",@"ปิดเสียงทั้งหมดจากตัวเกม",[self sw:g_mute key:@"mute"]],
    @[@"สั่นจอยจริง",@"เกมสั่นจอยที่ต่ออยู่ตอนโดนโจมตีหรือล้ม",[self sw:g_rumble key:@"rumble"]]],
  @[@[@"ภาษาเกม",@"ไทยใช้โฟลเดอร์ mods ทับไฟล์เกม English เล่นต้นฉบับ",[self segment:@[@"ไทย",@"English"] tags:@[@1,@0] width:170 selected:(g_thai?0:1) key:@"thai"]],
    @[@"โฟลเดอร์ม็อด",@"โฟลเดอร์ mods ในแอป",self.modsValue],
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
 [self tabTap:self.tabBtns[0]];
 [self refresh];}
-(void)selectISO{
 UIDocumentPickerViewController*pk=[[UIDocumentPickerViewController alloc]
  initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
 pk.delegate=self;[self presentViewController:pk animated:YES completion:nil];}
-(void)documentPicker:(UIDocumentPickerViewController*)c didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls{
 NSURL*u=urls.firstObject;if(!u)return;
 // Copying ~7.8 GB synchronously on the main thread freezes the UI and
 // iOS watchdog-kills the app (looks like a black screen / crash).
 // Copy on a background queue to a temp name; only swap on success so a
 // failed import never deletes a working ISO. Errors are shown+logged.
 self.status.text=@"กำลังนำเข้าไฟล์เกม\nรอสักครู่ อย่าปิดแอป"; self.playBtn.enabled=NO;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  BOOL sc=[u startAccessingSecurityScopedResource];
  NSString*dest=[Docs() stringByAppendingPathComponent:@"UFC Undisputed 3.iso"];
  NSString*tmp=[dest stringByAppendingString:@".importing"];
  NSFileManager*fm=NSFileManager.defaultManager;
  [fm removeItemAtPath:tmp error:nil];
  NSError*err=nil;
  BOOL ok=[fm copyItemAtPath:u.path toPath:tmp error:&err];
  if(sc)[u stopAccessingSecurityScopedResource];
  if(ok){[fm removeItemAtPath:dest error:nil];
   ok=[fm moveItemAtPath:tmp toPath:dest error:&err];}
  unsigned long long sz=ok?[fm attributesOfItemAtPath:dest error:nil].fileSize:0;
  LogLine([NSString stringWithFormat:@"import: ok=%d size=%llu error=%@",
   ok,sz,err.localizedDescription?:@"(none)"]);
  dispatch_async(dispatch_get_main_queue(),^{
   if(ok)[self refresh];
   else{self.status.text=[NSString stringWithFormat:@"นำเข้าไฟล์เกมไม่สำเร็จ\n%@",
     err.localizedDescription?:@"ไฟล์อาจเสียหายหรือพื้นที่เต็ม"];
    self.playBtn.enabled=FindISO()!=nil;}});});}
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
 LogLine(@"play: pressed");
 NSString*iso=FindISO(); NSString*assets=[Docs() stringByAppendingPathComponent:@"assets"];
 NSString*xex=[assets stringByAppendingPathComponent:@"default.xex"];
 NSString*marker=[assets stringByAppendingPathComponent:@".ufc3-installed"];
 NSFileManager*fm=NSFileManager.defaultManager;
 BOOL installed=[fm fileExistsAtPath:marker]&&[fm attributesOfItemAtPath:xex error:nil].fileSize>0;
 LogLine([NSString stringWithFormat:@"play: iso=%@ installed=%d xexExists=%d",
  iso?:@"(none)",installed,[fm fileExistsAtPath:xex]]);
 if(!installed){
  if(!iso){
   self.status.text=@"ยังไม่มีไฟล์เกม\nเลือกไฟล์ ISO เพื่อเริ่มเล่น";
   LogLine(@"play: no ISO, abort");return;}
  self.status.text=@"กำลังติดตั้งไฟล์เกมครั้งแรก\nรอสักครู่ อย่าปิดแอป"; self.playBtn.enabled=NO;
  NSString*isoPath=[Docs() stringByAppendingPathComponent:iso];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
   BOOL ok=NO; NSString*err=nil;
   @try{ok=InstallGame(isoPath,assets);err=g_installError;}
   @catch(NSException*e){ok=NO;err=e.reason;
    LogLine([NSString stringWithFormat:@"play: install exception %@",e.reason]);}
   dispatch_async(dispatch_get_main_queue(),^{
    if(ok){LogLine(@"play: install ok, continuing to engine");[self play];}
    else{
     self.status.text=[NSString stringWithFormat:@"ติดตั้งไฟล์เกมไม่สำเร็จ\n%@",
      err?:@"ไฟล์ ISO อาจไม่ถูกต้อง"];
     self.playBtn.enabled=YES;
     LogLine([NSString stringWithFormat:@"play: install failed: %@",err]);}});});
  return;}
 // Installed: overlay Thai mods + write config off the main thread, then
 // hand over to the engine. Any failure is shown, never a silent crash.
 self.status.text=@"กำลังเตรียมเกม\nรอสักครู่"; self.playBtn.enabled=NO;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  NSString*err=nil;
  @try{
   // Thai overlay runs on EVERY Play (not only first install),
   // so updating Documents/mods always takes effect on the next launch.
   NSString*mods=[Docs() stringByAppendingPathComponent:@"mods"];
   [fm createDirectoryAtPath:mods withIntermediateDirectories:YES attributes:nil error:nil];
   BOOL modsPresent=g_thai&&[fm contentsOfDirectoryAtPath:mods error:nil].count>0;
   if(modsPresent){
    if(!OverlayMods(mods,assets))
     LogLine(@"play: WARNING mods overlay incomplete, Thai may not show (see mods: lines above)");}
   else LogLine(g_thai?@"play: mods folder empty, playing without Thai mod":@"play: language=English, Thai overlay skipped");
   NSString*escaped=[[assets stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   NSString*escUser=[[ [Docs() stringByAppendingPathComponent:@"user"]
    stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   NSString*escCache=[[ [Docs() stringByAppendingPathComponent:@"cache"]
    stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   NSString*escMods=[[mods stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
    stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
   // Engine reads Documents/ufc3.toml (GetAppRootFolder=Documents on iOS,
   // name "ufc3"). user_data_root/cache_path MUST be here or in env:
   // otherwise OnConfigurePaths falls back to the read-only app bundle.
   int vw=(g_res*16/9)&~1; if(vw<640)vw=640; int vh=g_res<480?480:g_res;
   NSString*toml=[NSString stringWithFormat:
    @"game_data_root = \"%@\"\nuser_data_root = \"%@\"\ncache_path = \"%@\"\nmods_root = \"%@\"\ngpu_backend = \"vulkan\"\nresolution = \"%dx%d\"\nvideo_mode_width = %d\nvideo_mode_height = %d\nvideo_mode_refresh_rate = %d.0\nvsync = %s\nswap_post_effect = \"%s\"\nnative_2x_msaa = %s\npresent_letterbox = %s\npresent_safe_area_x = %d\npresent_safe_area_y = %d\npresent_allow_overscan_cutoff = %s\npresent_dither = %s\naudio_mute = %s\nhid_rumble_enabled = %s\nshow_fps_counter = %s\nasync_shader_compilation = %s\nstore_shaders = %s\nvulkan_async_skip_incomplete_frames = %s\ndepth_float24_convert_in_pixel_shader = %s\n",
    escaped,escUser,escCache,escMods,vw,vh,vw,vh,g_fps,
    g_vsync?"true":"false",g_fxaa==2?"fxaa_extreme":(g_fxaa==1?"fxaa":"none"),
    g_msaa?"true":"false",g_letterbox?"true":"false",g_safeArea,g_safeArea,
    g_safeArea<100?"true":"false",g_dither?"true":"false",g_mute?"true":"false",
    g_rumble?"true":"false",g_fpsCounter?"true":"false",g_asyncShader?"true":"false",
    g_storeShaders?"true":"false",g_skipIncomplete?"true":"false",
    g_depthConvert?"true":"false"];
   NSError*werr=nil;
   NSString*tomlPath=[Docs() stringByAppendingPathComponent:@"ufc3.toml"];
   if(![toml writeToFile:tomlPath atomically:YES encoding:NSUTF8StringEncoding error:&werr])
    err=[NSString stringWithFormat:@"เขียนไฟล์ตั้งค่าไม่ได้: %@",werr.localizedDescription];
   else LogLine([NSString stringWithFormat:@"play: ufc3.toml written: %@",toml]);
   // Extra copies where the engine might look for its config.
   [toml writeToFile:[assets stringByAppendingPathComponent:@"ufc3.toml"]
    atomically:YES encoding:NSUTF8StringEncoding error:nil];
   [toml writeToFile:[[Docs() stringByAppendingPathComponent:@"user"]
    stringByAppendingPathComponent:@"ufc3.toml"]
    atomically:YES encoding:NSUTF8StringEncoding error:nil];
   // Also point cwd + env at Documents so the engine finds ufc3.toml
   // regardless of which search path it uses.
   [[NSFileManager defaultManager]changeCurrentDirectoryPath:Docs()];
   setenv("REX_GAME_DATA_ROOT",assets.UTF8String,1);
   setenv("REX_USER_DATA_ROOT",[[Docs() stringByAppendingPathComponent:@"user"] UTF8String],1);
   setenv("REX_CACHE_PATH",[[Docs() stringByAppendingPathComponent:@"cache"] UTF8String],1);
   setenv("REX_MODS_ROOT",mods.UTF8String,1);
   setenv("REX_GPU_BACKEND","vulkan",1);
  }@catch(NSException*e){err=e.reason;
   LogLine([NSString stringWithFormat:@"play: prepare exception %@",e.reason]);}
  dispatch_async(dispatch_get_main_queue(),^{
   if(err){
    self.status.text=[NSString stringWithFormat:@"เตรียมเกมไม่สำเร็จ\n%@",err];
    self.playBtn.enabled=YES;return;}
   [self startEngine];});});}
-(void)startEngine{
 LogLine(@"play: handing over to engine");
 if(@available(iOS 16.0,*)){
  [g_win.windowScene requestGeometryUpdateWithPreferences:
   [[UIWindowSceneGeometryPreferencesIOS alloc]
    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape] errorHandler:nil];}
 [UIViewController attemptRotationToDeviceOrientation];
 g_win.hidden=YES;ModsInfo();
 // Build 36: all menu settings -> real cvars via env (see ApplySettingsEnv).
 ApplySettingsEnv();
 NSString*cache=[Docs() stringByAppendingPathComponent:@"cache"];
 [[NSFileManager defaultManager]createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil];
 setenv("UFC3_CACHE_DIR",cache.UTF8String,1);
 setenv("REX_CACHE_PATH",cache.UTF8String,1);
 setenv("XDG_CACHE_HOME",cache.UTF8String,1);
 setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS","0",1);
 setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS","1",1);
 setenv("MVK_CONFIG_FAST_MATH_ENABLED","1",1);
 setenv("MVK_CONFIG_RESUME_LOST_DEVICE","1",1);
 setenv("MVK_CONFIG_LOG_LEVEL","0",1);
 LogLine([NSString stringWithFormat:@"play: env set fps=%d res=%d vsync=%d fxaa=%d msaa=%d letterbox=%d safe=%d mute=%d rumble=%d thai=%d, signalling engine start",g_fps,g_res,g_vsync,g_fxaa,g_msaa,g_letterbox,g_safeArea,g_mute,g_rumble,g_thai]);
 [self dismissViewControllerAnimated:NO completion:nil];
 g_done=YES;if(g_sem)dispatch_semaphore_signal(g_sem);}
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
  g_win.windowLevel=UIWindowLevelAlert+1;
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
