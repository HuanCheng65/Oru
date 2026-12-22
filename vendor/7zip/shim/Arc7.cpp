// arc7: flat C interface to 7-Zip's archive handlers. See arc7.h.
// Licensed under the GNU LGPL v2.1 or later, like the 7-Zip code it is
// linked with.

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <mutex>
#include <new>
#include <string>
#include <vector>
#include <algorithm>

#include "../../../Common/MyWindows.h"
#include "../../../Common/MyCom.h"
#include "../../../Common/MyString.h"
#include "../../../Common/StringConvert.h"
#include "../../../Common/UTFConvert.h"
#include "../../../Windows/PropVariant.h"
#include "../../Common/FileStreams.h"
#include "../../Common/StreamObjects.h"
#include "../../Common/StreamUtils.h"
#include "../../Archive/IArchive.h"
#include "../../IPassword.h"
#include "../../PropID.h"

#include "arc7.h"

STDAPI GetNumberOfFormats(UINT32 *numFormats);
STDAPI GetHandlerProperty2(UInt32 formatIndex, PROPID propID, PROPVARIANT *value);
STDAPI CreateObject(const GUID *clsid, const GUID *iid, void **outObject);

using NWindows::NCOM::CPropVariant;

// Names cross this interface as UTF-8, and macOS file names are UTF-8.
// When the library loads, 7-Zip picks how to convert multibyte names from
// the C locale; a process that never called setlocale() is in "C", which
// would turn every non-ASCII name into Latin-1 mojibake.
static void ForceUtf8()
{
  static std::once_flag once;
  std::call_once(once, [] { g_ForceToUTF8 = true; });
}

static std::string ToUtf8(const UString &u)
{
  AString a;
  ConvertUnicodeToUTF8(u, a);
  return std::string(a.Ptr(), a.Len());
}

static UString FromUtf8(const char *s)
{
  UString u;
  ConvertUTF8ToUnicode(AString(s), u);
  return u;
}

static void CopyOut(char *dst, size_t cap, const std::string &s)
{
  const size_t n = std::min(s.size(), cap - 1);
  memcpy(dst, s.data(), n);
  dst[n] = 0;
}

static std::string Lower(const std::string &s)
{
  std::string r(s);
  for (char &c : r)
    if (c >= 'A' && c <= 'Z')
      c = (char)(c - 'A' + 'a');
  return r;
}

// ---------------------------------------------------------------------------
// Format table

struct CFormat
{
  std::string Name;
  GUID ClassId;
  std::vector<std::string> Exts;
  std::vector<std::string> Sigs;
  UInt32 SigOffset;
};

static std::string BstrBytes(const CPropVariant &p)
{
  if (p.vt != VT_BSTR || !p.bstrVal)
    return std::string();
  return std::string((const char *)p.bstrVal, ::SysStringByteLen(p.bstrVal));
}

static HRESULT LoadFormats(std::vector<CFormat> &out)
{
  UInt32 n = 0;
  RINOK(GetNumberOfFormats(&n))
  for (UInt32 i = 0; i < n; i++)
  {
    CFormat f;
    CPropVariant name, cls, ext, sig, msig, off;
    GetHandlerProperty2(i, NArchive::NHandlerPropID::kName, &name);
    GetHandlerProperty2(i, NArchive::NHandlerPropID::kClassID, &cls);
    GetHandlerProperty2(i, NArchive::NHandlerPropID::kExtension, &ext);
    GetHandlerProperty2(i, NArchive::NHandlerPropID::kSignature, &sig);
    GetHandlerProperty2(i, NArchive::NHandlerPropID::kMultiSignature, &msig);
    GetHandlerProperty2(i, NArchive::NHandlerPropID::kSignatureOffset, &off);
    const std::string clsBytes = BstrBytes(cls);
    if (name.vt != VT_BSTR || clsBytes.size() != sizeof(GUID))
      continue;
    f.Name = ToUtf8(UString(name.bstrVal));
    memcpy(&f.ClassId, clsBytes.data(), sizeof(GUID));
    if (ext.vt == VT_BSTR)
    {
      const std::string all = Lower(ToUtf8(UString(ext.bstrVal)));
      size_t start = 0;
      while (start <= all.size())
      {
        const size_t sp = all.find(' ', start);
        const std::string e = all.substr(start, sp == std::string::npos ? std::string::npos : sp - start);
        if (!e.empty())
          f.Exts.push_back(e);
        if (sp == std::string::npos)
          break;
        start = sp + 1;
      }
    }
    const std::string s = BstrBytes(sig);
    if (!s.empty())
      f.Sigs.push_back(s);
    // A multi-signature is a run of length-prefixed byte strings.
    const std::string m = BstrBytes(msig);
    for (size_t p = 0; p < m.size();)
    {
      const size_t len = (unsigned char)m[p++];
      if (len > m.size() - p)
        break;
      f.Sigs.push_back(m.substr(p, len));
      p += len;
    }
    f.SigOffset = off.vt == VT_UI4 ? off.ulVal : 0;
    out.push_back(f);
  }
  return S_OK;
}

// ---------------------------------------------------------------------------
// Open

class COpenCallback Z7_final:
  public IArchiveOpenCallback,
  public IArchiveOpenVolumeCallback,
  public ICryptoGetTextPassword,
  public CMyUnknownImp
{
  Z7_IFACES_IMP_UNK_3(IArchiveOpenCallback, IArchiveOpenVolumeCallback, ICryptoGetTextPassword)
public:
  AString Dir;          // folder of the first volume, with a trailing '/'
  UString FirstName;    // file name of the first volume
  bool HasPassword;
  UString Password;
  bool PasswordAsked;
  std::string Missing;  // first volume that was looked for and not found
  std::string Failure;  // a volume that exists but could not be opened
  unsigned Opened;      // other volumes opened by the last Open

  COpenCallback(): HasPassword(false), PasswordAsked(false), Opened(0) {}
};

Z7_COM7F_IMF(COpenCallback::SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::SetCompleted(const UInt64 *, const UInt64 *)) { return S_OK; }

Z7_COM7F_IMF(COpenCallback::GetProperty(PROPID propID, PROPVARIANT *value))
{
  CPropVariant prop;
  if (propID == kpidName)
    prop = FirstName;
  prop.Detach(value);
  return S_OK;
}

Z7_COM7F_IMF(COpenCallback::GetStream(const wchar_t *name, IInStream **inStream))
{
  *inStream = NULL;
  const std::string n = ToUtf8(UString(name));
  AString path = Dir;
  path += n.c_str();
  CInFileStream *spec = new CInFileStream;
  CMyComPtr<IInStream> s(spec);
  if (!spec->Open(path))
  {
    // Only an absent file is a missing volume; anything else (too many
    // open files, no permission) is an error with its own cause.
    if (errno != ENOENT)
    {
      if (Failure.empty())
        Failure = "cannot open volume " + n + ": " + strerror(errno);
      return E_FAIL;
    }
    if (Missing.empty())
      Missing = n;
    return S_FALSE;
  }
  Opened++;
  *inStream = s.Detach();
  return S_OK;
}

Z7_COM7F_IMF(COpenCallback::CryptoGetTextPassword(BSTR *password))
{
  PasswordAsked = true;
  if (!HasPassword)
    return E_ABORT;
  return StringToBstr(Password, password);
}

// A raw disk device (/dev/rdisk…): it takes only whole-block reads at whole
// blocks, and its size comes from the driver, neither of which 7-Zip's
// handlers or its file stream allow for.
Z7_CLASS_IMP_COM_1(
  CDeviceInStream
  , IInStream
)
  Z7_IFACE_COM7_IMP(ISequentialInStream)
  int Fd = -1;
  UInt64 Size = 0, Pos = 0;
  UInt64 BufStart = 0;
  size_t BufLen = 0;
  std::vector<Byte> Buf;
public:
  ~CDeviceInStream() { if (Fd >= 0) close(Fd); }
  bool Open(const char *path)
  {
    Fd = open(path, O_RDONLY | O_CLOEXEC);
    if (Fd < 0)
      return false;
    uint32_t block = 0;
    uint64_t count = 0;
    if (ioctl(Fd, DKIOCGETBLOCKSIZE, &block) != 0 || ioctl(Fd, DKIOCGETBLOCKCOUNT, &count) != 0 || block == 0)
      return false;
    Size = (UInt64)block * count;
    Buf.resize(std::max<size_t>(1 << 20, block));
    return true;
  }
};

Z7_COM7F_IMF(CDeviceInStream::Read(void *data, UInt32 size, UInt32 *processed))
{
  if (processed)
    *processed = 0;
  if (size == 0 || Pos >= Size)
    return S_OK;
  if (Pos < BufStart || Pos >= BufStart + BufLen)
  {
    // The buffer is a power of two no smaller than a block, so both ends are whole blocks.
    BufStart = Pos / Buf.size() * Buf.size();
    BufLen = 0;
    const size_t want = (size_t)std::min<UInt64>(Buf.size(), Size - BufStart);
    const ssize_t n = pread(Fd, Buf.data(), want, (off_t)BufStart);
    if (n < 0)
      return HRESULT_FROM_WIN32((DWORD)errno);
    if ((size_t)n != want)
      return E_FAIL;
    BufLen = want;
  }
  const size_t at = (size_t)(Pos - BufStart);
  const UInt32 n = (UInt32)std::min<size_t>(size, BufLen - at);
  memcpy(data, Buf.data() + at, n);
  Pos += n;
  if (processed)
    *processed = n;
  return S_OK;
}

Z7_COM7F_IMF(CDeviceInStream::Seek(Int64 offset, UInt32 origin, UInt64 *position))
{
  switch (origin)
  {
    case STREAM_SEEK_SET: break;
    case STREAM_SEEK_CUR: offset += (Int64)Pos; break;
    case STREAM_SEEK_END: offset += (Int64)Size; break;
    default: return STG_E_INVALIDFUNCTION;
  }
  if (offset < 0)
    return HRESULT_WIN32_ERROR_NEGATIVE_SEEK;
  Pos = (UInt64)offset;
  if (position)
    *position = Pos;
  return S_OK;
}

struct arc7_archive
{
  CMyComPtr<IInStream> File;
  CMyComPtr<IInArchive> Outer;  // the Split handler, when the file is a .001
  CMyComPtr<IInArchive> Arc;
  std::vector<std::string> Paths, Links, Hards;
  std::vector<arc7_item> Items;
  std::string Comment;
  bool HasComment = false;
};

static UInt32 ReadErrorFlags(IInArchive *a)
{
  CPropVariant p;
  if (a->GetArchiveProperty(kpidErrorFlags, &p) == S_OK && p.vt == VT_UI4)
    return p.ulVal;
  return 0;
}

static HRESULT ReadHead(IInStream *s, size_t want, std::string &head)
{
  head.assign(want, '\0');
  size_t got = 0;
  RINOK(s->Seek(0, STREAM_SEEK_SET, NULL))
  while (got < want)
  {
    UInt32 n = 0;
    RINOK(s->Read(&head[got], (UInt32)(want - got), &n))
    if (n == 0)
      break;
    got += n;
  }
  head.resize(got);
  return S_OK;
}

static bool SignatureMatches(const CFormat &f, const std::string &head)
{
  for (const std::string &sig : f.Sigs)
    if (head.size() >= f.SigOffset + sig.size() && head.compare(f.SigOffset, sig.size(), sig) == 0)
      return true;
  return false;
}

// Opens `stream` with the first handler that claims it: handlers whose
// signature matches come first, then handlers registered for `ext`. A
// handler that rejects the data as "not my format" passes it on; any
// other failure (bad password, damage) is that format's answer and ends
// the search.
// A disk image is told by the trailer in its last 512 bytes. It starts with
// its first compressed block, which for an LZMA or bzip2 image reads as an
// .xz or .bz2 file.
static HRESULT IsDiskImage(IInStream *stream, bool &is)
{
  is = false;
  UInt64 size = 0;
  RINOK(stream->Seek(0, STREAM_SEEK_END, &size))
  if (size < 512)
    return S_OK;
  RINOK(stream->Seek((Int64)(size - 512), STREAM_SEEK_SET, NULL))
  char magic[4];
  RINOK(ReadStream_FAIL(stream, magic, sizeof(magic)))
  is = memcmp(magic, "koly", 4) == 0;
  return S_OK;
}

static HRESULT Detect(const std::vector<CFormat> &formats, IInStream *stream, const std::string &ext,
                      COpenCallback *cb, CMyComPtr<IInArchive> &out, arc7_status *st, char *formatOut)
{
  std::string head;
  RINOK(ReadHead(stream, 1 << 16, head))
  std::vector<size_t> order;
  for (size_t i = 0; i < formats.size(); i++)
    if (SignatureMatches(formats[i], head))
      order.push_back(i);
  for (size_t i = 0; i < formats.size(); i++)
    if (std::find(order.begin(), order.end(), i) == order.end()
        && std::find(formats[i].Exts.begin(), formats[i].Exts.end(), ext) != formats[i].Exts.end())
      order.push_back(i);
  bool diskImage;
  RINOK(IsDiskImage(stream, diskImage))
  if (diskImage)
    for (size_t i = 0; i < formats.size(); i++)
      if (formats[i].Name == "Dmg")
      {
        order.erase(std::remove(order.begin(), order.end(), i), order.end());
        order.insert(order.begin(), i);
      }

  for (size_t i : order)
  {
    const CFormat &f = formats[i];
    CMyComPtr<IInArchive> a;
    const HRESULT cr = CreateObject(&f.ClassId, &IID_IInArchive, (void **)&a);
    if (cr != S_OK)
      return cr;
    if (f.Name == "zstd")
    {
      // By default the zstd handler reads only the first frame header and
      // reports no size until it has decoded the stream. "parse" walks
      // every frame at open (ZstdHandler.cpp), so the size is known
      // whenever all frames record their content size.
      CMyComPtr<ISetProperties> setProps;
      a.QueryInterface(IID_ISetProperties, (void **)&setProps);
      if (!setProps)
        return E_NOINTERFACE;
      const wchar_t *names[1] = { L"parse" };
      CPropVariant values[1];
      values[0] = true;
      RINOK(setProps->SetProperties(names, values, 1))
    }
    RINOK(stream->Seek(0, STREAM_SEEK_SET, NULL))
    cb->PasswordAsked = false;
    cb->Opened = 0;
    const UInt64 maxCheckStart = 0;
    const HRESULT r = a->Open(stream, &maxCheckStart, cb);
    CopyOut(formatOut, sizeof(st->format), f.Name);
    st->error_flags = ReadErrorFlags(a);
    st->password_asked = cb->PasswordAsked ? 1 : 0;
    if (r == S_OK)
    {
      out = a;
      return S_OK;
    }
    const bool notMine = r == S_FALSE && !cb->PasswordAsked
        && (st->error_flags & ~kpv_ErrorFlags_IsNotArc) == 0;
    if (!notMine)
      return r;
  }
  formatOut[0] = 0;
  st->error_flags = kpv_ErrorFlags_IsNotArc;
  return S_FALSE;
}

static std::string ExtOf(const std::string &name)
{
  const size_t dot = name.rfind('.');
  return dot == std::string::npos ? std::string() : Lower(name.substr(dot + 1));
}

static HRESULT ReadItems(arc7_archive *a)
{
  CPropVariant comment;
  if (a->Arc->GetArchiveProperty(kpidComment, &comment) == S_OK && comment.vt == VT_BSTR)
  {
    a->Comment = ToUtf8(UString(comment.bstrVal));
    a->HasComment = true;
  }
  UInt32 n = 0;
  RINOK(a->Arc->GetNumberOfItems(&n))
  a->Paths.resize(n);
  a->Links.resize(n);
  a->Hards.resize(n);
  a->Items.resize(n);
  for (UInt32 i = 0; i < n; i++)
  {
    arc7_item &it = a->Items[i];
    memset(&it, 0, sizeof(it));
    CPropVariant path, isDir, size, pack, mtime, attrib, posix, enc, sym, hard;
    a->Arc->GetProperty(i, kpidPath, &path);
    a->Arc->GetProperty(i, kpidIsDir, &isDir);
    a->Arc->GetProperty(i, kpidSize, &size);
    a->Arc->GetProperty(i, kpidPackSize, &pack);
    a->Arc->GetProperty(i, kpidMTime, &mtime);
    a->Arc->GetProperty(i, kpidAttrib, &attrib);
    a->Arc->GetProperty(i, kpidPosixAttrib, &posix);
    a->Arc->GetProperty(i, kpidEncrypted, &enc);
    CPropVariant alt;
    a->Arc->GetProperty(i, kpidIsAltStream, &alt);
    it.alt_stream = alt.vt == VT_BOOL && alt.boolVal != VARIANT_FALSE;
    a->Arc->GetProperty(i, kpidSymLink, &sym);
    a->Arc->GetProperty(i, kpidHardLink, &hard);
    if (path.vt == VT_BSTR)
      a->Paths[i] = ToUtf8(UString(path.bstrVal));
    it.path = a->Paths[i].c_str();
    if (sym.vt == VT_BSTR)
    {
      a->Links[i] = ToUtf8(UString(sym.bstrVal));
      it.symlink = a->Links[i].c_str();
    }
    if (hard.vt == VT_BSTR)
    {
      a->Hards[i] = ToUtf8(UString(hard.bstrVal));
      it.hardlink = a->Hards[i].c_str();
    }
    it.is_dir = isDir.vt == VT_BOOL && isDir.boolVal != VARIANT_FALSE;
    it.encrypted = enc.vt == VT_BOOL && enc.boolVal != VARIANT_FALSE;
    if (size.vt == VT_UI8) { it.size = size.uhVal.QuadPart; it.size_defined = 1; }
    else if (size.vt == VT_UI4) { it.size = size.ulVal; it.size_defined = 1; }
    if (pack.vt == VT_UI8) { it.pack_size = pack.uhVal.QuadPart; it.pack_size_defined = 1; }
    else if (pack.vt == VT_UI4) { it.pack_size = pack.ulVal; it.pack_size_defined = 1; }
    if (mtime.vt == VT_FILETIME)
    {
      const UInt64 ft = ((UInt64)mtime.filetime.dwHighDateTime << 32) | mtime.filetime.dwLowDateTime;
      if (ft != 0)
      {
        // FILETIME counts 100 ns ticks from 1601-01-01 UTC.
        it.mtime = (Int64)(ft / 10000000) - (Int64)11644473600;
        it.mtime_nsec = (uint32_t)(ft % 10000000) * 100;
        it.mtime_defined = 1;
      }
    }
    if (posix.vt == VT_UI4)
    {
      it.posix_mode = posix.ulVal;
      it.posix_mode_defined = 1;
    }
    else if (attrib.vt == VT_UI4 && (attrib.ulVal & 0x8000) != 0)
    {
      // FILE_ATTRIBUTE_UNIX_EXTENSION: st_mode lives in the high 16 bits.
      it.posix_mode = attrib.ulVal >> 16;
      it.posix_mode_defined = 1;
    }
  }
  return S_OK;
}

static int32_t OpenImpl(const char *path, const char *password, arc7_archive **out, arc7_status *st)
{
  std::vector<CFormat> formats;
  const HRESULT fr = LoadFormats(formats);
  if (fr != S_OK)
  {
    st->hresult = (int32_t)fr;
    CopyOut(st->message, sizeof(st->message), "cannot read 7-Zip's format table");
    return 1;
  }
  const std::string full(path);
  const size_t slash = full.rfind('/');
  const std::string dir = slash == std::string::npos ? std::string() : full.substr(0, slash + 1);
  const std::string name = slash == std::string::npos ? full : full.substr(slash + 1);

  struct stat info;
  CMyComPtr<IInStream> file;
  bool opened;
  if (stat(path, &info) == 0 && S_ISCHR(info.st_mode))
  {
    CDeviceInStream *spec = new CDeviceInStream;
    file = spec;
    opened = spec->Open(path);
  }
  else
  {
    CInFileStream *spec = new CInFileStream;
    file = spec;
    opened = spec->Open(AString(path));
  }
  if (!opened)
  {
    st->hresult = (int32_t)E_FAIL;
    CopyOut(st->message, sizeof(st->message), "cannot open file: " + full);
    return 1;
  }

  COpenCallback *cbSpec = new COpenCallback;
  CMyComPtr<IArchiveOpenCallback> cb(cbSpec);
  cbSpec->Dir = AString(dir.c_str());
  cbSpec->FirstName = FromUtf8(name.c_str());
  if (password)
  {
    cbSpec->HasPassword = true;
    cbSpec->Password = FromUtf8(password);
  }

  arc7_archive *a = new arc7_archive;
  a->File = file;
  HRESULT r;
  // Parts the Split handler joined, before the archive inside is detected.
  unsigned splitParts = 0;
  if (ExtOf(name) == "001")
  {
    // A byte split: join the parts with the Split handler, then detect the
    // archive inside by the extension before ".001".
    std::vector<CFormat> split;
    for (const CFormat &f : formats)
      if (f.Name == "Split")
        split.push_back(f);
    r = Detect(split, file, "001", cbSpec, a->Outer, st, st->format);
    if (r == S_OK)
    {
      CMyComPtr<IInArchiveGetStream> getStream;
      a->Outer.QueryInterface(IID_IInArchiveGetStream, (void **)&getStream);
      CMyComPtr<ISequentialInStream> seq;
      if (getStream)
        r = getStream->GetStream(0, &seq);
      else
        r = E_NOINTERFACE;
      CMyComPtr<IInStream> joined;
      if (r == S_OK && seq)
        seq.QueryInterface(IID_IInStream, (void **)&joined);
      if (r == S_OK && !joined)
        r = E_NOINTERFACE;
      splitParts = cbSpec->Opened;
      if (r == S_OK)
        r = Detect(formats, joined, ExtOf(name.substr(0, name.size() - 4)), cbSpec, a->Arc, st, st->inner_format);
    }
  }
  else
  {
    r = Detect(formats, file, ExtOf(name), cbSpec, a->Arc, st, st->format);
    // A disk image lists its partitions; what it holds is the file system
    // (APFS, HFS+) on the partition 7-Zip names as its main one, opened
    // as 7zz does. The image stays open as the outer handler.
    CPropVariant main;
    if (r == S_OK && std::string(st->format) == "Dmg"
        && a->Arc->GetArchiveProperty(kpidMainSubfile, &main) == S_OK && main.vt == VT_UI4)
    {
      CMyComPtr<IInArchiveGetStream> getStream;
      a->Arc.QueryInterface(IID_IInArchiveGetStream, (void **)&getStream);
      CMyComPtr<ISequentialInStream> seq;
      r = getStream ? getStream->GetStream(main.ulVal, &seq) : E_NOINTERFACE;
      CMyComPtr<IInStream> partition;
      if (r == S_OK && seq)
        seq.QueryInterface(IID_IInStream, (void **)&partition);
      if (r == S_OK && !partition)
        r = E_NOINTERFACE;
      if (r == S_OK)
      {
        a->Outer = a->Arc;
        a->Arc.Release();
        r = Detect(formats, partition, "", cbSpec, a->Arc, st, st->inner_format);
      }
    }
  }

  st->hresult = (int32_t)r;
  st->volumes = 1 + splitParts + cbSpec->Opened;
  CopyOut(st->missing_volume, sizeof(st->missing_volume), cbSpec->Missing);
  CopyOut(st->message, sizeof(st->message), cbSpec->Failure);
  if (r != S_OK || !cbSpec->Failure.empty())
  {
    delete a;
    return 1;
  }
  const HRESULT ir = ReadItems(a);
  if (ir != S_OK)
  {
    st->hresult = (int32_t)ir;
    CopyOut(st->message, sizeof(st->message), "cannot read the archive's item list");
    delete a;
    return 1;
  }
  *out = a;
  return 0;
}

int32_t arc7_open(const char *path, const char *password, arc7_archive **out, arc7_status *st)
{
  *out = NULL;
  memset(st, 0, sizeof(*st));
  try
  {
    ForceUtf8();
    return OpenImpl(path, password, out, st);
  }
  catch (const std::bad_alloc &)
  {
    CopyOut(st->message, sizeof(st->message), "out of memory");
  }
  catch (...)
  {
    CopyOut(st->message, sizeof(st->message), "exception inside 7-Zip while opening");
  }
  st->hresult = (int32_t)E_FAIL;
  return 1;
}

uint32_t arc7_count(const arc7_archive *a)
{
  return (uint32_t)a->Items.size();
}

const char *arc7_comment(const arc7_archive *a)
{
  return a->HasComment ? a->Comment.c_str() : NULL;
}

int32_t arc7_item_info(const arc7_archive *a, uint32_t index, arc7_item *out)
{
  if (index >= a->Items.size())
    return 1;
  *out = a->Items[index];
  return 0;
}

// ---------------------------------------------------------------------------
// Extract

class COutStream Z7_final:
  public ISequentialOutStream,
  public CMyUnknownImp
{
  Z7_IFACES_IMP_UNK_1(ISequentialOutStream)
public:
  const arc7_extract_callbacks *Cb;
};

Z7_COM7F_IMF(COutStream::Write(const void *data, UInt32 size, UInt32 *processedSize))
{
  if (processedSize)
    *processedSize = 0;
  if (size == 0)
    return S_OK;
  if (Cb->write(Cb->ctx, (const uint8_t *)data, size) != 0)
    return E_ABORT;
  if (processedSize)
    *processedSize = size;
  return S_OK;
}

class CExtractCallback Z7_final:
  public IArchiveExtractCallback,
  public ICryptoGetTextPassword,
  public CMyUnknownImp
{
  Z7_IFACES_IMP_UNK_2(IArchiveExtractCallback, ICryptoGetTextPassword)
  Z7_IFACE_COM7_IMP(IProgress)
public:
  const arc7_extract_callbacks *Cb;
  UInt64 Total;
  bool HasPassword;
  UString Password;
  bool PasswordAsked;
  UInt32 Index;
  Int32 AskMode;

  CExtractCallback(): Cb(NULL), Total(0), HasPassword(false), PasswordAsked(false), Index(0), AskMode(0) {}
};

Z7_COM7F_IMF(CExtractCallback::SetTotal(UInt64 size))
{
  Total = size;
  return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::SetCompleted(const UInt64 *completeValue))
{
  return Cb->progress(Cb->ctx, completeValue ? *completeValue : 0, Total) != 0 ? E_ABORT : S_OK;
}

Z7_COM7F_IMF(CExtractCallback::GetStream(UInt32 index, ISequentialOutStream **outStream, Int32 askExtractMode))
{
  *outStream = NULL;
  Index = index;
  AskMode = askExtractMode;
  if (askExtractMode != NArchive::NExtract::NAskMode::kExtract)
    return S_OK;
  const int32_t rc = Cb->begin(Cb->ctx, index);
  if (rc == ARC7_NO_DATA)
    return S_OK;
  if (rc != 0)
    return E_ABORT;
  COutStream *spec = new COutStream;
  spec->Cb = Cb;
  CMyComPtr<ISequentialOutStream> s(spec);
  *outStream = s.Detach();
  return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::PrepareOperation(Int32 /* askExtractMode */))
{
  return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 opRes))
{
  return Cb->end(Cb->ctx, Index, opRes, AskMode) != 0 ? E_ABORT : S_OK;
}

Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword(BSTR *password))
{
  PasswordAsked = true;
  if (!HasPassword)
    return E_ABORT;
  return StringToBstr(Password, password);
}

static int32_t ExtractImpl(arc7_archive *a, const uint32_t *indices, uint32_t count, const char *password,
                           const arc7_extract_callbacks *cb, arc7_status *st)
{
  // IInArchive::Extract requires sorted indices.
  std::vector<UInt32> sorted;
  if (indices && count != 0)
  {
    sorted.assign(indices, indices + count);
    std::sort(sorted.begin(), sorted.end());
    sorted.erase(std::unique(sorted.begin(), sorted.end()), sorted.end());
  }
  CExtractCallback *spec = new CExtractCallback;
  CMyComPtr<IArchiveExtractCallback> ecb(spec);
  spec->Cb = cb;
  if (password)
  {
    spec->HasPassword = true;
    spec->Password = FromUtf8(password);
  }
  const HRESULT r = sorted.empty()
      ? a->Arc->Extract(NULL, (UInt32)(Int32)-1, 0, ecb)
      : a->Arc->Extract(sorted.data(), (UInt32)sorted.size(), 0, ecb);
  st->hresult = (int32_t)r;
  st->password_asked = spec->PasswordAsked ? 1 : 0;
  st->error_flags = ReadErrorFlags(a->Arc);
  return r == S_OK ? 0 : 1;
}

int32_t arc7_extract(arc7_archive *a, const uint32_t *indices, uint32_t count, const char *password,
                     const arc7_extract_callbacks *cb, arc7_status *st)
{
  memset(st, 0, sizeof(*st));
  try
  {
    return ExtractImpl(a, indices, count, password, cb, st);
  }
  catch (const std::bad_alloc &)
  {
    CopyOut(st->message, sizeof(st->message), "out of memory");
  }
  catch (...)
  {
    CopyOut(st->message, sizeof(st->message), "exception inside 7-Zip while extracting");
  }
  st->hresult = (int32_t)E_FAIL;
  return 1;
}

void arc7_close(arc7_archive *a)
{
  // Releasing the handlers closes them.
  delete a;
}

// ---------------------------------------------------------------------------
// Writing

class CCallbackOutStream Z7_final:
  public IOutStream,
  public CMyUnknownImp
{
  Z7_IFACES_IMP_UNK_1(IOutStream)
  Z7_IFACE_COM7_IMP(ISequentialOutStream)
public:
  const arc7_create_callbacks *Cb;
};

Z7_COM7F_IMF(CCallbackOutStream::Write(const void *data, UInt32 size, UInt32 *processedSize))
{
  if (processedSize)
    *processedSize = 0;
  if (size == 0)
    return S_OK;
  if (Cb->write(Cb->ctx, (const uint8_t *)data, size) != 0)
    return E_FAIL;
  if (processedSize)
    *processedSize = size;
  return S_OK;
}

Z7_COM7F_IMF(CCallbackOutStream::Seek(Int64 offset, UInt32 seekOrigin, UInt64 *newPosition))
{
  uint64_t pos = 0;
  if (Cb->seek(Cb->ctx, offset, (int32_t)seekOrigin, &pos) != 0)
    return E_FAIL;
  if (newPosition)
    *newPosition = pos;
  return S_OK;
}

Z7_COM7F_IMF(CCallbackOutStream::SetSize(UInt64 newSize))
{
  return Cb->set_size(Cb->ctx, newSize) != 0 ? E_FAIL : S_OK;
}

/// One item of the archive being written: an item of the archive it is
/// updated from (Keep >= 0, renamed when Item->path is set), or a new one.
struct CSlot
{
  Int64 Keep;
  const arc7_new_item *Item;
};

class CUpdateCallback Z7_final:
  public IArchiveUpdateCallback,
  public ICryptoGetTextPassword2,
  public ICryptoGetTextPassword,
  public CMyUnknownImp
{
  Z7_IFACES_IMP_UNK_3(IArchiveUpdateCallback, ICryptoGetTextPassword2, ICryptoGetTextPassword)
  Z7_IFACE_COM7_IMP(IProgress)
public:
  std::vector<CSlot> Slots;
  /// The archive kept items come from; NULL for a new archive.
  IInArchive *In;
  const arc7_create_callbacks *Cb;
  UInt64 Total;
  bool HasPassword;
  UString Password;
  /// First failure that 7-Zip's HRESULT would not explain on its own.
  std::string Failure;

  CUpdateCallback(): In(NULL), Cb(NULL), Total(0), HasPassword(false) {}
};

Z7_COM7F_IMF(CUpdateCallback::SetTotal(UInt64 size))
{
  Total = size;
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::SetCompleted(const UInt64 *completeValue))
{
  return Cb->progress(Cb->ctx, completeValue ? *completeValue : 0, Total) != 0 ? E_ABORT : S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetUpdateItemInfo(UInt32 index, Int32 *newData, Int32 *newProps, UInt32 *indexInArchive))
{
  if (index >= Slots.size())
    return E_INVALIDARG;
  const CSlot &s = Slots[index];
  // A kept item's data is copied as it is stored (a solid block is
  // repacked only when items of it are left out); a rename is new props.
  const bool kept = s.Keep >= 0;
  if (newData)
    *newData = kept ? 0 : 1;
  if (newProps)
    *newProps = (!kept || s.Item->path) ? 1 : 0;
  if (indexInArchive)
    *indexInArchive = kept ? (UInt32)s.Keep : (UInt32)(Int32)-1;
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetProperty(UInt32 index, PROPID propID, PROPVARIANT *value))
{
  if (index >= Slots.size())
    return E_INVALIDARG;
  const CSlot &s = Slots[index];
  if (s.Keep >= 0)
  {
    // A renamed item: 7-Zip asks for every property once props are new,
    // and an empty answer would drop its attributes and times. All but
    // the name come from the archive it is kept from.
    if (propID == kpidPath)
    {
      CPropVariant prop;
      prop = FromUtf8(s.Item->path);
      prop.Detach(value);
      return S_OK;
    }
    return In->GetProperty((UInt32)s.Keep, propID, value);
  }
  const arc7_new_item &it = *s.Item;
  CPropVariant prop;
  switch (propID)
  {
    case kpidPath: prop = FromUtf8(it.path); break;
    case kpidIsDir: prop = (it.is_dir != 0); break;
    case kpidSize: prop = (UInt64)it.size; break;
    case kpidMTime:
    {
      // FILETIME counts 100 ns ticks from 1601-01-01 UTC.
      const UInt64 ticks = (UInt64)(it.mtime + (Int64)11644473600) * 10000000 + it.mtime_nsec / 100;
      FILETIME ft;
      ft.dwLowDateTime = (DWORD)ticks;
      ft.dwHighDateTime = (DWORD)(ticks >> 32);
      prop = ft;
      break;
    }
    case kpidAttrib:
    {
      // FILE_ATTRIBUTE_UNIX_EXTENSION: st_mode in the high 16 bits, read
      // back by every 7-Zip as the POSIX type and permissions.
      UInt32 a = 0x8000 | ((UInt32)it.posix_mode << 16);
      // Directories carry DIRECTORY, everything else ARCHIVE, as the 7zz
      // command line writes them, so Windows tools show the same bits.
      a |= it.is_dir ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_ARCHIVE;
      prop = a;
      break;
    }
    case kpidIsAnti: prop = false; break;
    default: break;
  }
  prop.Detach(value);
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetStream(UInt32 index, ISequentialInStream **inStream))
{
  *inStream = NULL;
  if (index >= Slots.size() || Slots[index].Keep >= 0)
    return E_INVALIDARG;
  const arc7_new_item &it = *Slots[index].Item;
  if (it.is_dir)
    return S_OK;
  if (it.link_target)
  {
    Create_BufInStream_WithNewBuffer(it.link_target, strlen(it.link_target), inStream);
    return S_OK;
  }
  CInFileStream *spec = new CInFileStream;
  CMyComPtr<ISequentialInStream> s(spec);
  if (!spec->Open(AString(it.source)))
  {
    // S_FALSE would make 7-Zip skip the file and still report success.
    if (Failure.empty())
      Failure = std::string("cannot read ") + it.source + ": " + strerror(errno);
    return E_FAIL;
  }
  *inStream = s.Detach();
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::SetOperationResult(Int32 operationResult))
{
  if (operationResult != NArchive::NUpdate::NOperationResult::kOK && Failure.empty())
    Failure = "7-Zip reported operation result " + std::to_string(operationResult) + " while storing an item";
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword2(Int32 *passwordIsDefined, BSTR *password))
{
  *passwordIsDefined = HasPassword ? 1 : 0;
  return StringToBstr(HasPassword ? Password : UString(), password);
}

// Asked when encrypted items of a solid block are repacked.
Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword(BSTR *password))
{
  if (!HasPassword)
  {
    if (Failure.empty())
      Failure = "an encrypted block must be repacked and no password was given";
    return E_ABORT;
  }
  return StringToBstr(Password, password);
}

static int32_t SetWriteOptions(IOutArchive *out, const arc7_create_options *opt, arc7_status *st)
{
  // Names as 7-Zip's handlers parse them (Common/HandlerOut.cpp: "x";
  // 7z/7zHandlerOut.cpp: "he").
  CMyComPtr<ISetProperties> setProps;
  out->QueryInterface(IID_ISetProperties, (void **)&setProps);
  if (!setProps)
  {
    st->hresult = (int32_t)E_NOINTERFACE;
    CopyOut(st->message, sizeof(st->message), "the 7z writer takes no properties");
    return 1;
  }
  const wchar_t *names[2] = { L"x", L"he" };
  CPropVariant values[2];
  values[0] = (UInt32)opt->level;
  values[1] = (opt->encrypt_names != 0);
  const HRESULT r = setProps->SetProperties(names, values, opt->encrypt_names ? 2 : 1);
  if (r != S_OK)
  {
    st->hresult = (int32_t)r;
    CopyOut(st->message, sizeof(st->message), "the 7z writer refused the compression options");
    return 1;
  }
  return 0;
}

static int32_t Write7z(IOutArchive *out, IInArchive *in, std::vector<CSlot> &&slots, const char *password,
                       const arc7_create_callbacks *cb, arc7_status *st)
{
  CCallbackOutStream *streamSpec = new CCallbackOutStream;
  CMyComPtr<IOutStream> stream(streamSpec);
  streamSpec->Cb = cb;
  CUpdateCallback *ucSpec = new CUpdateCallback;
  CMyComPtr<IArchiveUpdateCallback> uc(ucSpec);
  ucSpec->Slots = std::move(slots);
  ucSpec->In = in;
  ucSpec->Cb = cb;
  if (password)
  {
    ucSpec->HasPassword = true;
    ucSpec->Password = FromUtf8(password);
  }
  const HRESULT r = out->UpdateItems(stream, (UInt32)ucSpec->Slots.size(), uc);
  st->hresult = (int32_t)r;
  CopyOut(st->message, sizeof(st->message), ucSpec->Failure);
  return (r == S_OK && ucSpec->Failure.empty()) ? 0 : 1;
}

static int32_t Create7zImpl(const arc7_new_item *items, uint32_t count, const char *password,
                            const arc7_create_options *opt, const arc7_create_callbacks *cb, arc7_status *st)
{
  std::vector<CFormat> formats;
  const HRESULT fr = LoadFormats(formats);
  if (fr != S_OK)
  {
    st->hresult = (int32_t)fr;
    CopyOut(st->message, sizeof(st->message), "cannot read 7-Zip's format table");
    return 1;
  }
  const CFormat *sevenZ = NULL;
  for (const CFormat &f : formats)
    if (f.Name == "7z")
      sevenZ = &f;
  if (!sevenZ)
  {
    st->hresult = (int32_t)E_FAIL;
    CopyOut(st->message, sizeof(st->message), "7-Zip has no 7z format");
    return 1;
  }
  CMyComPtr<IOutArchive> out;
  HRESULT r = CreateObject(&sevenZ->ClassId, &IID_IOutArchive, (void **)&out);
  if (r != S_OK)
  {
    st->hresult = (int32_t)r;
    CopyOut(st->message, sizeof(st->message), "cannot create the 7z writer");
    return 1;
  }
  CopyOut(st->format, sizeof(st->format), "7z");
  if (SetWriteOptions(out, opt, st) != 0)
    return 1;
  std::vector<CSlot> slots(count);
  for (uint32_t i = 0; i < count; i++)
    slots[i] = CSlot{ -1, &items[i] };
  return Write7z(out, NULL, std::move(slots), password, cb, st);
}

static int32_t Update7zImpl(arc7_archive *a, const arc7_update_item *items, uint32_t count, const char *password,
                            const arc7_create_options *opt, const arc7_create_callbacks *cb, arc7_status *st)
{
  if (a->Outer)
  {
    st->hresult = (int32_t)E_NOTIMPL;
    CopyOut(st->message, sizeof(st->message), "a split archive cannot be updated");
    return 1;
  }
  CMyComPtr<IOutArchive> out;
  a->Arc.QueryInterface(IID_IOutArchive, (void **)&out);
  if (!out)
  {
    st->hresult = (int32_t)E_NOINTERFACE;
    CopyOut(st->message, sizeof(st->message), "this format cannot be updated");
    return 1;
  }
  CopyOut(st->format, sizeof(st->format), "7z");
  if (SetWriteOptions(out, opt, st) != 0)
    return 1;
  const UInt32 have = (UInt32)a->Items.size();
  std::vector<CSlot> slots(count);
  for (uint32_t i = 0; i < count; i++)
  {
    if (items[i].keep_index >= (Int64)have)
    {
      st->hresult = (int32_t)E_INVALIDARG;
      CopyOut(st->message, sizeof(st->message), "kept item " + std::to_string(items[i].keep_index) + " is not in the archive");
      return 1;
    }
    slots[i] = CSlot{ items[i].keep_index < 0 ? -1 : items[i].keep_index, &items[i].item };
  }
  return Write7z(out, a->Arc, std::move(slots), password, cb, st);
}

int32_t arc7_create_7z(const arc7_new_item *items, uint32_t count, const char *password,
                       const arc7_create_options *opt, const arc7_create_callbacks *cb, arc7_status *st)
{
  memset(st, 0, sizeof(*st));
  try
  {
    ForceUtf8();
    return Create7zImpl(items, count, password, opt, cb, st);
  }
  catch (const std::bad_alloc &)
  {
    CopyOut(st->message, sizeof(st->message), "out of memory");
  }
  catch (...)
  {
    CopyOut(st->message, sizeof(st->message), "exception inside 7-Zip while creating a 7z");
  }
  st->hresult = (int32_t)E_FAIL;
  return 1;
}

int32_t arc7_update_7z(arc7_archive *a, const arc7_update_item *items, uint32_t count, const char *password,
                       const arc7_create_options *opt, const arc7_create_callbacks *cb, arc7_status *st)
{
  memset(st, 0, sizeof(*st));
  try
  {
    ForceUtf8();
    return Update7zImpl(a, items, count, password, opt, cb, st);
  }
  catch (const std::bad_alloc &)
  {
    CopyOut(st->message, sizeof(st->message), "out of memory");
  }
  catch (...)
  {
    CopyOut(st->message, sizeof(st->message), "exception inside 7-Zip while updating a 7z");
  }
  st->hresult = (int32_t)E_FAIL;
  return 1;
}
