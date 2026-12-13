// SPDX-License-Identifier: GPL-3.0-or-later
// KFC4 layout/content-hash port based on Brabb3l/kfc-parser; see the bundled
// KFC-PARSER-LICENSE.txt and sources retained with this development project.
// Windows PowerShell 5.1 / C# 5. No game file is ever opened for writing.
using System;
using System.IO;
using System.Text;
using System.Linq;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Security.Cryptography;
using System.Runtime.InteropServices;
using System.ComponentModel;
using System.Web.Script.Serialization;

namespace EnsKo {
 public static class Engine {
  const int Alignment = 4096, MaxChunk = 64 * 1024 * 1024, MaxLocale = 64 * 1024 * 1024;
  static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
  static readonly uint[][] InvTables = MakeInvTables();
  static JavaScriptSerializer Json() { return new JavaScriptSerializer { MaxJsonLength = 64 * 1024 * 1024, RecursionLimit = 128 }; }
  static void Check(bool ok, string why) { if (!ok) throw new InvalidDataException(why); }
  static uint U32(byte[] b, int p) { Check(p >= 0 && (long)p + 4 <= b.Length, "u32 outside data"); return BitConverter.ToUInt32(b,p); }
  static ushort U16(byte[] b, int p) { Check(p >= 0 && (long)p + 2 <= b.Length, "u16 outside data"); return BitConverter.ToUInt16(b,p); }
  static ulong U64(byte[] b, int p) { Check(p >= 0 && (long)p + 8 <= b.Length, "u64 outside data"); return BitConverter.ToUInt64(b,p); }
  static void Put(byte[] b, int p, uint v) { Check(p >= 0 && (long)p + 4 <= b.Length, "write u32 outside data"); Buffer.BlockCopy(BitConverter.GetBytes(v),0,b,p,4); }
  static byte[] Part(byte[] b, int p, int n) { Check(p >= 0 && n >= 0 && (long)p+n <= b.Length,"slice outside data"); byte[] r=new byte[n]; Buffer.BlockCopy(b,p,r,0,n); return r; }
  static bool Eq(byte[] a,byte[] b) { return a.Length==b.Length && a.SequenceEqual(b); }
  static string Hex(byte[] b) { return BitConverter.ToString(b).Replace("-","").ToLowerInvariant(); }
  static byte[] Unhex(string s) { Check(s!=null && s.Length%2==0,"Invalid hex"); byte[] b=new byte[s.Length/2]; for(int i=0;i<b.Length;i++) b[i]=byte.Parse(s.Substring(i*2,2),NumberStyles.HexNumber,CultureInfo.InvariantCulture); return b; }
  static string Sha(byte[] bytes) { using(SHA256 h=SHA256.Create()) return Hex(h.ComputeHash(bytes)); }
  static string Sha(Stream stream) { long p=stream.Position; stream.Position=0; try { using(SHA256 h=SHA256.Create()) return Hex(h.ComputeHash(stream)); } finally {stream.Position=p;} }
  static string Full(string p) { string v=Path.GetFullPath(p); Check(Path.IsPathRooted(v),"Absolute path required"); NoLinks(v); return v; }
  static void NoLinks(string p) { string at=Path.GetFullPath(p); while(!String.IsNullOrEmpty(at)) { if(File.Exists(at)||Directory.Exists(at)) Check((File.GetAttributes(at)&FileAttributes.ReparsePoint)==0,"Linked path is unsupported: "+at); string parent=Path.GetDirectoryName(at); if(parent==at) break; at=parent; } }
  static object Field(Dictionary<string,object> d,string key) { object o; Check(d.TryGetValue(key,out o),"Missing JSON field: "+key); return o; }
  static Dictionary<string,object> Obj(object o) { var d=o as Dictionary<string,object>; Check(d!=null,"Expected JSON object"); return d; }
  static object[] Arr(object o) { var a=o as object[]; Check(a!=null,"Expected JSON array"); return a; }
  static uint Num(object o) { return Convert.ToUInt32(o,CultureInfo.InvariantCulture); }
  static string Str(object o) { Check(o is string,"Expected JSON string"); return (string)o; }
  static long Align(long n,int a) { return checked((n+a-1)/a*a); }
  static int Int(long n) { Check(n>=0 && n<=Int32.MaxValue,"Data exceeds supported memory limits"); return (int)n; }
  static uint UInt(long n) { Check(n>=0 && n<=UInt32.MaxValue,"KFC u32 overflow"); return (uint)n; }
  static string VolumeName(int n) { return "enshrouded_"+n.ToString("000",CultureInfo.InvariantCulture)+".dat"; }

  // AESDEC equivalent inverse cipher round, exactly as hash/content.rs.
  static byte Mul(byte a,byte b) { int r=0,x=a,y=b; for(int i=0;i<8;i++) { if((y&1)!=0)r^=x; x=((x<<1)^((x&128)!=0?0x11b:0))&255; y>>=1; } return (byte)r; }
  static byte Pow(byte a,int n) { byte r=1; while(n>0) { if((n&1)!=0)r=Mul(r,a); a=Mul(a,a); n>>=1; } return r; }
  static int Rol8(int n,int k) { return ((n<<k)|(n>>(8-k)))&255; }
  static uint[][] MakeInvTables() {
   byte[] inv=new byte[256]; for(int x=0;x<256;x++) { int y=x==0?0:Pow((byte)x,254); int s=y^Rol8(y,1)^Rol8(y,2)^Rol8(y,3)^Rol8(y,4)^0x63; inv[s]=(byte)x; }
   uint[][] t=new uint[4][]; for(int k=0;k<4;k++)t[k]=new uint[256];
   for(int i=0;i<256;i++) { byte s=inv[i]; uint a=Mul(s,14),b=Mul(s,9),c=Mul(s,13),d=Mul(s,11); t[0][i]=a|(b<<8)|(c<<16)|(d<<24); t[1][i]=d|(a<<8)|(b<<16)|(c<<24); t[2][i]=c|(d<<8)|(a<<16)|(b<<24); t[3][i]=b|(c<<8)|(d<<16)|(a<<24); } return t;
  }
  static void AesDec(byte[] s,byte[] key,int offset) {
   uint a=InvTables[0][s[0]]^InvTables[1][s[13]]^InvTables[2][s[10]]^InvTables[3][s[7]]^U32(key,offset);
   uint b=InvTables[0][s[4]]^InvTables[1][s[1]]^InvTables[2][s[14]]^InvTables[3][s[11]]^U32(key,offset+4);
   uint c=InvTables[0][s[8]]^InvTables[1][s[5]]^InvTables[2][s[2]]^InvTables[3][s[15]]^U32(key,offset+8);
   uint d=InvTables[0][s[12]]^InvTables[1][s[9]]^InvTables[2][s[6]]^InvTables[3][s[3]]^U32(key,offset+12);
   Put(s,0,a); Put(s,4,b); Put(s,8,c); Put(s,12,d);
  }
  public static byte[] ComputeContentGuid(byte[] data) {
   byte[][] s=new byte[4][]; for(int k=0;k<4;k++) { s[k]=new byte[16]; for(int i=0;i<16;i++)s[k][i]=(byte)(k*16+i); }
   int p=0; while((long)p+64<=data.Length) { for(int k=0;k<4;k++)AesDec(s[k],data,p+k*16); p+=64; }
   for(int k=0;k<3;k++)if((long)p+16<=data.Length) { AesDec(s[k],data,p);p+=16; }
   if(p<data.Length) { byte[] tail=new byte[16];Buffer.BlockCopy(data,p,tail,0,data.Length-p);AesDec(s[3],tail,0); }
   byte[] seed=new byte[16]; Buffer.BlockCopy(BitConverter.GetBytes(unchecked(0UL-(ulong)data.Length)),0,seed,0,8); Buffer.BlockCopy(BitConverter.GetBytes((ulong)data.Length+1),0,seed,8,8);
   AesDec(s[3],seed,0);AesDec(s[2],seed,0);AesDec(s[1],seed,0);AesDec(s[0],seed,0);AesDec(s[2],s[3],0);AesDec(s[0],s[1],0);AesDec(s[2],seed,0);AesDec(s[0],s[2],0);AesDec(s[0],seed,0);
   Put(s[0],0,(uint)data.Length); return s[0];
  }
  sealed class Native : IDisposable {
   [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr LoadLibraryEx(string file,IntPtr reserved,uint flags);
   [DllImport("kernel32.dll",CharSet=CharSet.Ansi,SetLastError=true)] static extern IntPtr GetProcAddress(IntPtr module,string name);
   [DllImport("kernel32.dll")] static extern bool FreeLibrary(IntPtr module);
   [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate UIntPtr Bound(UIntPtr size);
   [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate UIntPtr Compress([Out]byte[] dst,UIntPtr capacity,[In]byte[] src,UIntPtr size,int level);
   [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate UIntPtr Decompress([Out]byte[] dst,UIntPtr capacity,[In]byte[] src,UIntPtr size);
   [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate uint Error(UIntPtr code);
   [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr ErrorName(UIntPtr code);
   IntPtr handle; Bound bound; Compress compress; Decompress decompress; Error error; ErrorName errorName;
   T Proc<T>(string name) where T:class { IntPtr p=GetProcAddress(handle,name);Check(p!=IntPtr.Zero,"Missing zstd export: "+name);return Marshal.GetDelegateForFunctionPointer(p,typeof(T)) as T; }
   public Native(string file) { Check(IntPtr.Size==8,"64-bit Windows PowerShell is required"); file=Full(file);Check(File.Exists(file),"Compression dependency missing");handle=LoadLibraryEx(file,IntPtr.Zero,0x1100);if(handle==IntPtr.Zero)throw new Win32Exception(Marshal.GetLastWin32Error(),"Cannot load compression dependency"); try {bound=Proc<Bound>("ZSTD_compressBound");compress=Proc<Compress>("ZSTD_compress");decompress=Proc<Decompress>("ZSTD_decompress");error=Proc<Error>("ZSTD_isError");errorName=Proc<ErrorName>("ZSTD_getErrorName");}catch{Dispose();throw;} }
   long Result(UIntPtr n) { Check(error(n)==0,"zstd: "+Marshal.PtrToStringAnsi(errorName(n)));ulong v=n.ToUInt64();Check(v<=Int32.MaxValue,"zstd output too large");return (long)v; }
   public byte[] Decode(byte[] bytes,int size) { Check(size>=0&&size<=MaxChunk,"Unsupported compressed chunk size");byte[] r=new byte[size];Check(Result(decompress(r,(UIntPtr)(uint)size,bytes,(UIntPtr)(uint)bytes.Length))==size,"zstd decompressed size mismatch");return r; }
   public byte[] Encode(byte[] bytes) { long capacity=Result(bound((UIntPtr)(uint)bytes.Length));byte[] dst=new byte[Int(capacity)];long n=Result(compress(dst,(UIntPtr)(uint)dst.Length,bytes,(UIntPtr)(uint)bytes.Length,3));return Part(dst,0,Int(n)); }
   public void Dispose() { if(handle!=IntPtr.Zero){FreeLibrary(handle);handle=IntPtr.Zero;} }
  }
  sealed class Section { public int At,Count; public Section(byte[] k,int p,int stride) {At=Int((long)p+U32(k,p));Count=Int(U32(k,p+4));Check(At>=0&&(long)At+(long)Count*stride<=k.Length,"KFC table out of bounds at "+p);} }
  sealed class Resource { public string Guid;public uint Type;public int Offset,Size; }
  sealed class Chunk { public int Descriptor,Index,Start,Size;public uint Offset,Allocated,Compressed; }
  sealed class Content { public byte[] Key,Value;public int OriginalOrder; }
  sealed class Source : IDisposable {
   public readonly Dictionary<string,FileStream> Streams=new Dictionary<string,FileStream>(StringComparer.OrdinalIgnoreCase);
   public FileStream Open(string p) {p=Full(p);FileStream s;if(!Streams.TryGetValue(p,out s)){s=new FileStream(p,FileMode.Open,FileAccess.Read,FileShare.Read);Streams.Add(p,s);}return s;}
   public byte[] Read(string p,long offset,int count) {FileStream s=Open(p);Check(offset>=0&&count>=0&&offset+count<=s.Length,"Read outside file: "+p);s.Position=offset;byte[] b=new byte[count];int n=0;while(n<count){int got=s.Read(b,n,count-n);Check(got>0,"Unexpected EOF");n+=got;}return b;}
   public List<object> Records() {return Streams.OrderBy(x=>x.Key,StringComparer.OrdinalIgnoreCase).Select(x=>(object)new Dictionary<string,object>{{"name",Path.GetFileName(x.Key)},{"path",x.Key},{"size",x.Value.Length},{"sha256",Sha(x.Value)}}).ToList();}
   public void Dispose(){foreach(var s in Streams.Values)s.Dispose();}
  }
  sealed class Archive {
   public byte[] Index;public string ResourcePath,Version;public int Containers;public Section ContainerSection,Keys,Values,Buckets,Locations,ResourceKeys,ResourceValues,ChunksSection;
   public List<Resource> Resources=new List<Resource>();public List<Chunk> Chunks=new List<Chunk>(); public List<Content> Contents=new List<Content>();
   public Dictionary<string,Content> ContentMap=new Dictionary<string,Content>();public Dictionary<int,byte[]> Cache=new Dictionary<int,byte[]>();
   Source source;Native native;
   public Archive(string directory,Source src,Native n) {
    source=src;native=n;string kp=Path.Combine(directory,"enshrouded.kfc");long length=src.Open(kp).Length;Check(length>=144&&length<=64*1024*1024,"Unsupported KFC index length");Index=src.Read(kp,0,Int(length));Check(Encoding.ASCII.GetString(Index,0,4)=="KFC4","Only KFC4 archives are supported");Check(U32(Index,4)<=Index.Length&&U32(Index,4)>=144,"Invalid declared KFC size");
    Section version=new Section(Index,16,1);Version=Utf8.GetString(Index,version.At,version.Count).TrimEnd('\0');Check(Version.Length>0,"Missing source version");ContainerSection=new Section(Index,24,16);Containers=ContainerSection.Count;Check(Containers>0&&Containers<65535,"Unsupported container count");
    Buckets=new Section(Index,64,8);Keys=new Section(Index,72,16);Values=new Section(Index,80,16);Check(Keys.Count==Values.Count&&Keys.Count>0&&Keys.Count<=1000000,"Invalid content index");Check(Buckets.Count>0&&(Buckets.Count&(Buckets.Count-1))==0,"Invalid content buckets");
    for(int i=0;i<Keys.Count;i++){Content c=new Content{Key=Part(Index,Keys.At+i*16,16),Value=Part(Index,Values.At+i*16,16),OriginalOrder=i};Check(!ContentMap.ContainsKey(Hex(c.Key)),"Duplicate content key");ContentMap.Add(Hex(c.Key),c);Contents.Add(c);Check(U16(c.Value,6)<Containers,"Content volume outside container table");}
    ValidateBuckets(Index,Buckets,Contents);
    ResourceKeys=new Section(Index,96,32);ResourceValues=new Section(Index,104,8);Check(ResourceKeys.Count==ResourceValues.Count&&ResourceKeys.Count<=1000000,"Invalid resource index");
    for(int i=0;i<ResourceKeys.Count;i++){int p=ResourceKeys.At+i*32,v=ResourceValues.At+i*8;Resources.Add(new Resource{Guid=Hex(Part(Index,p,16)),Type=U32(Index,p+16),Offset=Int(U32(Index,v)),Size=(int)(U32(Index,v+4)&0xffffff)});}
    Locations=new Section(Index,48,12);Check(Locations.Count==1,"Only one resource location is supported");Check(U32(Index,Locations.At+8)==ResourceKeys.Count,"Resource location count mismatch");ChunksSection=new Section(Index,136,20);Check(ChunksSection.Count>0&&ChunksSection.Count<4096,"Unsupported resource chunk count");Check(ChunksSection.At>=4&&U32(Index,ChunksSection.At-4)==ChunksSection.Count,"Duplicate chunk count mismatch");
    ResourcePath=Path.Combine(directory,"enshrouded.kfc_resources");long dataLength=src.Open(ResourcePath).Length;long compressedTotal=0,sizeTotal=0;int cursor=0;
    for(int i=0;i<ChunksSection.Count;i++){int p=ChunksSection.At+i*20;Chunk c=new Chunk{Descriptor=p,Index=i,Offset=U32(Index,p),Allocated=U32(Index,p+4),Compressed=U32(Index,p+8),Start=Int(U32(Index,p+12)),Size=Int(U32(Index,p+16))};Check(c.Size>0&&c.Size<=MaxChunk,"Resource chunk exceeds bounds");Check(c.Offset%Alignment==0&&c.Allocated==Align(c.Compressed,Alignment)&&(long)c.Offset+c.Allocated<=dataLength,"Invalid chunk allocation");Check(c.Start==cursor,"Resource chunks must exactly cover logical stream");cursor=Int((long)cursor+c.Size);compressedTotal+=c.Compressed;sizeTotal+=c.Size;Chunks.Add(c);}
    Check(compressedTotal==U32(Index,Locations.At+4)&&sizeTotal==U32(Index,Locations.At),"Resource aggregate mismatch");
   }
   public byte[] ChunkBytes(Chunk c){byte[] bytes;if(!Cache.TryGetValue(c.Index,out bytes)){bytes=native.Decode(source.Read(ResourcePath,c.Offset,Int(c.Compressed)),c.Size);Cache.Add(c.Index,bytes);}return bytes;}
   public Resource Find(string guid,string type){uint hash=type==null?0:FNV(type);var found=Resources.Where(r=>r.Guid==guid.ToLowerInvariant()&&(type==null||r.Type==hash)).ToArray();Check(found.Length==1,"Missing or ambiguous resource: "+guid);return found[0];}
   public byte[] ReadResource(Resource r){byte[] result=new byte[r.Size];int cursor=r.Offset;foreach(Chunk c in Chunks){int lo=Math.Max(r.Offset,c.Start),hi=Math.Min(r.Offset+r.Size,c.Start+c.Size);if(lo>=hi)continue;Check(lo==cursor,"Resource chunk gap");Buffer.BlockCopy(ChunkBytes(c),lo-c.Start,result,lo-r.Offset,hi-lo);cursor=hi;}Check(cursor==(long)r.Offset+r.Size,"Resource outside chunks");return result;}
   public byte[] ReadContent(byte[] key,string game){Content c;Check(ContentMap.TryGetValue(Hex(key),out c),"Locale content not indexed");Check(U16(c.Value,4)==0,"Compressed locale content is unsupported");int size=Int(U32(key,0));Check(size>0&&size<=MaxLocale,"Unsupported locale size");return source.Read(Path.Combine(game,VolumeName(U16(c.Value,6))),U32(c.Value,0),size);}
  }
  static uint FNV(string text){uint h=2166136261;foreach(byte b in Utf8.GetBytes(text))h=unchecked((h^b)*16777619);return h;}
  static void ValidateBuckets(byte[] index,Section buckets,List<Content> contents){int cursor=0;for(int b=0;b<buckets.Count;b++){int p=buckets.At+b*8,start=Int(U32(index,p)),count=Int(U32(index,p+4));Check(start==cursor&&(long)start+count<=contents.Count,"Invalid static map bucket range");for(int j=start;j<start+count;j++)Check(U32(contents[j].Key,4)%(uint)buckets.Count==b,"Content assigned to wrong bucket");cursor+=count;}Check(cursor==contents.Count,"Content buckets omit entries");}
  sealed class Argument {public uint Id,Type;}
  sealed class Tag {public uint Id,Generic;public string Text;public List<Argument> Args;public string Metadata(){return "{\"arguments\":["+String.Join(",",Args.Select(a=>"{\"id\":"+a.Id.ToString(CultureInfo.InvariantCulture)+",\"type\":"+a.Type.ToString(CultureInfo.InvariantCulture)+"}"))+"],\"genericArguments\":"+Generic.ToString(CultureInfo.InvariantCulture)+"}";}public Tag Copy(){return new Tag{Id=Id,Generic=Generic,Text=Text,Args=Args.Select(a=>new Argument{Id=a.Id,Type=a.Type}).ToList()};}}
  static List<Tag> ParseLocale(byte[] bytes){Check(bytes.Length>=8,"Short locale");int start=Int(U32(bytes,0)),count=Int(U32(bytes,4));Check(count>=0&&count<1000000&&start>=8&&(long)start+(long)count*24<=bytes.Length,"Invalid locale tag table");var result=new List<Tag>();var ids=new HashSet<uint>();uint previous=0;for(int i=0;i<count;i++){int p=start+i*24;uint id=U32(bytes,p);Check(ids.Add(id)&&(i==0||id>previous),"Locale IDs not unique/sorted");previous=id;int t=Int((long)p+4+U32(bytes,p+4)),n=Int(U32(bytes,p+8)),ap=Int((long)p+12+U32(bytes,p+12)),ac=Int(U32(bytes,p+16));Check(t>=0&&(long)t+n<=bytes.Length&&ac<=1024&&ap>=0&&(long)ap+ac*8<=bytes.Length,"Locale string/arguments outside bounds");var args=new List<Argument>();for(int j=0;j<ac;j++)args.Add(new Argument{Id=U32(bytes,ap+j*8),Type=U32(bytes,ap+j*8+4)});result.Add(new Tag{Id=id,Text=Utf8.GetString(bytes,t,n),Args=args,Generic=U32(bytes,p+20)});}return result;}
  static Tag MetadataTag(uint id,string text,string metadata){var m=Obj(Json().DeserializeObject(metadata));var args=Arr(Field(m,"arguments")).Select(o=>Obj(o)).Select(d=>new Argument{Id=Num(Field(d,"id")),Type=Num(Field(d,"type"))}).ToList();Check(args.Count<=1024,"Too many arguments");return new Tag{Id=id,Text=text,Args=args,Generic=Num(Field(m,"genericArguments"))};}
  static byte[] SerializeLocale(List<Tag> tags){tags=tags.OrderBy(t=>t.Id).ToList();using(MemoryStream ms=new MemoryStream()){using(BinaryWriter w=new BinaryWriter(ms,Utf8,true)){w.Write((uint)8);w.Write((uint)tags.Count);w.Write(new byte[checked(tags.Count*24)]);for(int i=0;i<tags.Count;i++){Tag t=tags[i];byte[] s=Utf8.GetBytes(t.Text);long end=ms.Length;ms.Position=end;w.Write(s);w.Write((byte)0);while(ms.Position%4!=0)w.Write((byte)0);long ap=ms.Position;foreach(Argument a in t.Args){w.Write(a.Id);w.Write(a.Type);}long total=ms.Position;int p=8+i*24;ms.Position=p;w.Write(t.Id);w.Write(UInt(end-(p+4)));w.Write((uint)s.Length);w.Write(t.Args.Count==0?0:UInt(ap-(p+12)));w.Write((uint)t.Args.Count);w.Write(t.Generic);ms.Position=total;Check(total<=MaxLocale,"Generated locale too large");}return ms.ToArray();}}}
  sealed class ChangeRange {public int Start;public byte[] Before,After;public string Name;}
  static void AddRange(List<ChangeRange> changes,int start,byte[] before,byte[] after,string name){Check(before.Length==after.Length&&before.Length>0,"Resource repair length changed");Check(changes.All(c=>(long)start+before.Length<=c.Start||(long)c.Start+c.Before.Length<=start),"Resource repairs overlap");changes.Add(new ChangeRange{Start=start,Before=before,After=after,Name=name});}
  static void WriteZeros(Stream stream,long count){byte[] zeros=new byte[4096];while(count>0){int n=(int)Math.Min(count,zeros.Length);stream.Write(zeros,0,n);count-=n;}}
  static byte[] AppendTables(byte[] index,Archive a,byte[] key,int volume,long dataSize,long[] gapSizes){
   Check(gapSizes.Length==volume-a.Containers,"Gap container size count mismatch");Check(!a.ContentMap.ContainsKey(Hex(key)),"Generated content key already exists");byte[] value=new byte[16];Buffer.BlockCopy(BitConverter.GetBytes((ushort)volume),0,value,6,2);var all=new List<Content>(a.Contents);all.Add(new Content{Key=key,Value=value,OriginalOrder=all.Count});int bucketCount=1;while(bucketCount<all.Count)bucketCount=checked(bucketCount*2);all=all.OrderBy(c=>U32(c.Key,4)%(uint)bucketCount).ThenBy(c=>c.OriginalOrder).ToList();
   using(MemoryStream ms=new MemoryStream()){ms.Write(index,0,index.Length);using(BinaryWriter w=new BinaryWriter(ms,Utf8,true)){while(ms.Position%8!=0)w.Write((byte)0);long cp=ms.Position;w.Write(Part(index,a.ContainerSection.At,a.Containers*16));for(int i=a.Containers;i<=volume;i++){w.Write(i==volume?(ulong)dataSize:(ulong)gapSizes[i-a.Containers]);w.Write(i==volume?1UL:0UL);}long bp=ms.Position;int cursor=0;for(int b=0;b<bucketCount;b++){w.Write((uint)cursor);int start=cursor;while(cursor<all.Count&&U32(all[cursor].Key,4)%(uint)bucketCount==(uint)b)cursor++;w.Write((uint)(cursor-start));}long kp=ms.Position;foreach(Content c in all)w.Write(c.Key);long vp=ms.Position;foreach(Content c in all)w.Write(c.Value);long size=ms.Position;while(ms.Position%Alignment!=0)w.Write((byte)0);byte[] result=ms.ToArray();Put(result,4,UInt(size));SetSection(result,24,cp,volume+1);SetSection(result,64,bp,bucketCount);SetSection(result,72,kp,all.Count);SetSection(result,80,vp,all.Count);ValidateBuckets(result,new Section(result,64,8),all);return result;}}
  }
  static void SetSection(byte[] index,int p,long at,int count){Put(index,p,UInt(at-p));Put(index,p+4,(uint)count);}
  public static string Build(string gameDirectory,string outputDirectory,string catalogFile,string nativeDllPath){return BuildFromOriginal(gameDirectory,outputDirectory,catalogFile,nativeDllPath,gameDirectory);}
  public static string BuildFromOriginal(string gameDirectory,string outputDirectory,string catalogFile,string nativeDllPath,string originalIndexDirectory){
   string game=Full(gameDirectory),output=Full(outputDirectory),catalog=Full(catalogFile),dll=Full(nativeDllPath),original=Full(originalIndexDirectory);Check(Directory.Exists(game)&&Directory.Exists(original),"Missing game/original directory");Check(!String.Equals(game,output,StringComparison.OrdinalIgnoreCase)&&!String.Equals(original,output,StringComparison.OrdinalIgnoreCase),"Output must differ from source");Check(!Directory.Exists(output)||!Directory.EnumerateFileSystemEntries(output).Any(),"Output directory must be new or empty");Check(File.Exists(dll),"Missing compression DLL");
   byte[] catalogBytes=File.ReadAllBytes(catalog);var catalogObject=Obj(Json().DeserializeObject(Utf8.GetString(catalogBytes).TrimStart('\uFEFF')));Check(Num(Field(catalogObject,"schemaVersion"))==1,"Unsupported catalog schema");double minimum=Convert.ToDouble(Field(catalogObject,"minimumReuseFraction"),CultureInfo.InvariantCulture);Check(minimum>=0.8&&minimum<=1,"Unsafe minimum reuse fraction");var rows=Arr(Field(catalogObject,"rows"));Check(rows.Length>0&&rows.Length<1000000,"Invalid catalog rows");
   using(Native native=new Native(dll))using(Source source=new Source()){
    Archive a=new Archive(original,source,native);source.Open(Path.Combine(game,"enshrouded.exe"));Resource collectionResource=a.Find("a2b03b1673dc8b42b01aa11e2eff947c",null);byte[] collection=a.ReadResource(collectionResource);Check(collection.Length>=40,"Invalid localization collection");int lp=Int(32L+U32(collection,32)),lc=Int(U32(collection,36));Check(lc>0&&lc<=256&&(long)lp+lc*40<=collection.Length,"Invalid language table");int enAt=-1,koAt=-1;for(int i=0;i<lc;i++){int p=lp+i*40;uint id=U32(collection,p);if(id==1){Check(enAt<0,"Duplicate English locale");enAt=p;}if(id==13){Check(koAt<0,"Duplicate Korean locale");koAt=p;}}Check(enAt>=0&&koAt>=0,"English/Korean locale missing");byte[] enKey=Part(collection,enAt+8,16),koKey=Part(collection,koAt+8,16),enRaw=a.ReadContent(enKey,game),koRaw=a.ReadContent(koKey,game);Check(Eq(ComputeContentGuid(enRaw),enKey)&&Eq(ComputeContentGuid(koRaw),koKey),"Original content GUID verification failed");
    List<Tag> en=ParseLocale(enRaw),ko=ParseLocale(koRaw);var enMap=en.ToDictionary(t=>t.Id);var koMap=ko.ToDictionary(t=>t.Id);var result=ko.ToDictionary(t=>t.Id,t=>t.Copy());var seen=new HashSet<uint>();var skips=new List<object>();int matched=0,applied=0,added=0,metadataRepaired=0;
    foreach(object row in rows){var r=Obj(row);uint id=Num(Field(r,"id"));Check(seen.Add(id),"Duplicate catalog ID");string expectedEn=Str(Field(r,"en")),expectedEnMeta=Str(Field(r,"enMetadata")),after=Str(Field(r,"after"));object before=Field(r,"before"),koMetadata=Field(r,"koMetadata"),repairMetadata=Field(r,"repairMetadata");Tag et,kt;string reason=null;if(!enMap.TryGetValue(id,out et))reason="English ID absent";else if(et.Text!=expectedEn||et.Metadata()!=expectedEnMeta)reason="English text or argument signature changed";else if(before==null){if(koMap.ContainsKey(id))reason="Official Korean entry was added";}else if(!koMap.TryGetValue(id,out kt)||kt.Text!=Str(before)||kt.Metadata()!=Str(koMetadata))reason="Official Korean text or argument signature changed";
     if(reason!=null){skips.Add(new {id=id,reason=reason});continue;}matched++;Tag next;if(before==null){next=et.Copy();next.Text=after;result.Add(id,next);added++;}else{next=result[id];next.Text=after;applied++;}if(repairMetadata!=null){Tag repaired=MetadataTag(id,next.Text,Str(repairMetadata));Check(repaired.Args.Count==next.Args.Count,"Metadata repair changes argument count");result[id]=repaired;metadataRepaired++;}}
    Check((double)matched/rows.Length>=minimum,"Too many changed source entries: safe translation reuse threshold not met");
    foreach(Tag t in en)if(!result.ContainsKey(t.Id)){Tag fallback=t.Copy();result.Add(t.Id,fallback);added++;skips.Add(new{id=t.Id,reason="New missing Korean entry retained as current English fallback"});}
    List<Tag> final=result.Values.OrderBy(t=>t.Id).ToList();byte[] newKo=SerializeLocale(final),newKey=ComputeContentGuid(newKo);Check(!Eq(newKey,koKey),"No localization change was generated");List<Tag> roundtrip=ParseLocale(newKo);Check(roundtrip.Count==final.Count&&roundtrip.Zip(final,(x,y)=>x.Id==y.Id&&x.Text==y.Text&&x.Metadata()==y.Metadata()).All(v=>v),"Generated locale roundtrip failed");
    var changes=new List<ChangeRange>();AddRange(changes,collectionResource.Offset+koAt+8,koKey,newKey,"Korean localization content reference");var repairReports=new List<object>();foreach(object entry in Arr(Field(catalogObject,"resourceRepairs"))){var r=Obj(entry);string guid=Str(Field(r,"guid")),type=Str(Field(r,"typeName"));int off=Int(Num(Field(r,"byteOffset")));byte[] before=Unhex(Str(Field(r,"beforeHex"))),after=Unhex(Str(Field(r,"afterHex")));Check(before.Length==16&&after.Length==16,"Resource repairs must be 16 bytes");Resource target;try{target=a.Find(guid,type);}catch(InvalidDataException){repairReports.Add(new{guid=guid,status="SKIPPED",reason="Resource missing or ambiguous"});continue;}byte[] raw=a.ReadResource(target);if(Sha(raw)!=Str(Field(r,"originalSha256"))||(long)off+16>raw.Length||!Eq(Part(raw,off,16),before)){repairReports.Add(new{guid=guid,status="SKIPPED",reason="Resource original signature changed"});continue;}byte[] patched=(byte[])raw.Clone();Buffer.BlockCopy(after,0,patched,off,16);Check(Sha(patched)==Str(Field(r,"patchedSha256")),"Approved resource repair hash mismatch");AddRange(changes,target.Offset+off,before,after,guid);repairReports.Add(new{guid=guid,status="APPLIED",typeName=type,byteOffset=off,originalSha256=Sha(raw),patchedSha256=Sha(patched)});}
    int volume=a.Containers;var gapSizes=new List<long>();while(volume<1000){string existing=Path.Combine(game,VolumeName(volume));Check(!Directory.Exists(existing),"Container slot blocked by directory: "+VolumeName(volume));if(!File.Exists(existing))break;long gapLen=source.Open(existing).Length;Check(gapLen>=0&&gapLen%Alignment==0,"Existing unreferenced container has unaligned size: "+VolumeName(volume));gapSizes.Add(gapLen);volume++;}Check(volume<1000,"No free three-digit DAT container number");long newDataSize=Align(newKo.Length,Alignment);long[] gapArray=gapSizes.ToArray();byte[] index=AppendTables(a.Index,a,newKey,volume,newDataSize,gapArray);Directory.CreateDirectory(output);NoLinks(output);string dat=Path.Combine(output,VolumeName(volume));using(FileStream target=new FileStream(dat,FileMode.CreateNew,FileAccess.Write,FileShare.None)){target.Write(newKo,0,newKo.Length);WriteZeros(target,newDataSize-newKo.Length);}
    string resourceOut=Path.Combine(output,"enshrouded.kfc_resources");var chunkReports=new List<object>();long compressedTotal=a.Chunks.Sum(c=>(long)c.Compressed);using(FileStream target=new FileStream(resourceOut,FileMode.CreateNew,FileAccess.ReadWrite,FileShare.None)){FileStream src=source.Open(a.ResourcePath);src.Position=0;src.CopyTo(target);foreach(Chunk c in a.Chunks){var ranges=changes.Where(r=>r.Start<(long)c.Start+c.Size&&(long)r.Start+r.Before.Length>c.Start).ToList();if(ranges.Count==0)continue;byte[] raw=a.ChunkBytes(c),patched=(byte[])raw.Clone();foreach(ChangeRange r in ranges){int lo=Math.Max(r.Start,c.Start),hi=Math.Min(r.Start+r.Before.Length,c.Start+c.Size);Check(Eq(Part(raw,lo-c.Start,hi-lo),Part(r.Before,lo-r.Start,hi-lo)),"Resource repair before-bytes mismatch");Buffer.BlockCopy(r.After,lo-r.Start,patched,lo-c.Start,hi-lo);}for(int i=0;i<raw.Length;i++)if(raw[i]!=patched[i])Check(ranges.Any(r=>(long)c.Start+i>=r.Start&&(long)c.Start+i<r.Start+r.Before.Length),"Unexpected resource byte change");byte[] encoded=native.Encode(patched);long offset=Align(target.Length,Alignment);target.Position=target.Length;WriteZeros(target,offset-target.Length);target.Write(encoded,0,encoded.Length);long allocated=Align(encoded.Length,Alignment);WriteZeros(target,allocated-encoded.Length);Put(index,c.Descriptor,UInt(offset));Put(index,c.Descriptor+4,UInt(allocated));Put(index,c.Descriptor+8,(uint)encoded.Length);compressedTotal+=encoded.Length-(long)c.Compressed;Check(Eq(native.Decode(encoded,c.Size),patched),"Compressed chunk roundtrip failed");chunkReports.Add(new{chunkIndex=c.Index,logicalStart=c.Start,decompressedSize=c.Size,offset=offset,allocatedSize=allocated,compressedSize=encoded.Length});}target.Flush(true);Check(target.Length%Alignment==0,"Resource output missing alignment padding");}
    Put(index,a.Locations.At+4,UInt(compressedTotal));string indexOut=Path.Combine(output,"enshrouded.kfc");using(FileStream target=new FileStream(indexOut,FileMode.CreateNew,FileAccess.Write,FileShare.None)){target.Write(index,0,index.Length);target.Flush(true);}
    ValidateIndexDelta(a.Index,index,a,changes,volume,newDataSize,gapArray);var fileReports=new List<object>();foreach(string p in new[]{indexOut,resourceOut,dat})using(FileStream f=new FileStream(p,FileMode.Open,FileAccess.Read,FileShare.Read))fileReports.Add(new{name=Path.GetFileName(p),size=f.Length,sha256=Sha(f)});
    var dependencies=new List<object>();foreach(string p in new[]{catalog,dll,Path.Combine(Path.GetDirectoryName(dll),"engine.cs")})if(File.Exists(p))using(FileStream f=new FileStream(p,FileMode.Open,FileAccess.Read,FileShare.Read))dependencies.Add(new{name=Path.GetFileName(p),path=p,size=f.Length,sha256=Sha(f)});
    return Json().Serialize(new{status="PASS",sourceVersion=a.Version,files=fileReports,applied=applied,skipped=rows.Length-matched,added=added,koreanCount=final.Count,englishCount=en.Count,allocatedVolume=volume,sourceFiles=source.Records(),dependencyFiles=dependencies,catalogSha256=Sha(catalogBytes),skips=skips,resourceRepairs=repairReports,metadataRepairs=metadataRepaired,matchedCatalogRows=matched,catalogRows=rows.Length,reuseFraction=(double)matched/rows.Length,originalKoreanCount=ko.Count,koreanContentHash=Hex(newKey),hashAlgorithmSelfTest="PASS: current original English and Korean content GUIDs",chunks=chunkReports,containerCount=volume+1,gameFilesModified=false});
   }
  }
  static void ValidateIndexDelta(byte[] before,byte[] after,Archive a,List<ChangeRange> repairs,int volume,long newDataSize,long[] gapSizes){
   // Original index prefix is unchanged except explicit section relocations,
   // affected compressed chunk descriptors and their compressed-size aggregate.
   var allowed=new List<Tuple<int,int>>{Tuple.Create(4,4),Tuple.Create(24,8),Tuple.Create(64,24),Tuple.Create(a.Locations.At+4,4)};
   foreach(Chunk c in a.Chunks)if(repairs.Any(r=>r.Start<(long)c.Start+c.Size&&(long)r.Start+r.Before.Length>c.Start))allowed.Add(Tuple.Create(c.Descriptor,12));
   for(int i=0;i<before.Length;i++)if(before[i]!=after[i])Check(allowed.Any(r=>i>=r.Item1&&i<r.Item1+r.Item2),"Unapproved original index mutation at "+i);
   Check(after.Length>=before.Length,"Generated index was truncated");
   Section containers=new Section(after,24,16);Check(containers.Count==volume+1,"Generated container count mismatch");Check(Eq(Part(before,a.ContainerSection.At,a.Containers*16),Part(after,containers.At,a.Containers*16)),"Original container records changed");
   for(int i=a.Containers;i<=volume;i++){long expectSz=i==volume?newDataSize:gapSizes[i-a.Containers];ulong expectCnt=i==volume?1UL:0UL;Check(U64(after,containers.At+i*16)==(ulong)expectSz&&U64(after,containers.At+i*16+8)==expectCnt,"Generated container entry mismatch at "+i);}
   Section keys=new Section(after,72,16),values=new Section(after,80,16);Check(keys.Count==a.Keys.Count+1&&values.Count==keys.Count,"Generated content map count mismatch");var map=new Dictionary<string,byte[]>();for(int i=0;i<keys.Count;i++)map.Add(Hex(Part(after,keys.At+i*16,16)),Part(after,values.At+i*16,16));foreach(Content c in a.Contents)Check(map.ContainsKey(Hex(c.Key))&&Eq(map[Hex(c.Key)],c.Value),"Original content mapping changed");
  }
 }
}
