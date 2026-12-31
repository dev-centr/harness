module harness.gpudecomp;

import core.sync.mutex : Mutex;
import std.conv : to;
import std.file : exists;
import std.format : format;
import std.json : JSONValue;
import std.process : environment;
import std.string : fromStringz, strip, toStringz;

/// Runtime descriptor for GPU decompression support and automatic CPU fallback.
struct GpuDecompInfo
{
    bool available;
    string backend;            // "opencl", "none"
    string deviceName;
    string platformName;
    string[] supportedCodecs;  // e.g. ["lz4"]
    string fallback;           // "cpu"
    string initError;

    JSONValue toJson() const
    {
        JSONValue o = JSONValue.emptyObject;
        o["available"] = JSONValue(available);
        o["backend"] = JSONValue(backend);
        if (deviceName.length)
            o["deviceName"] = JSONValue(deviceName);
        if (platformName.length)
            o["platformName"] = JSONValue(platformName);
        JSONValue arr = JSONValue.emptyArray;
        foreach (c; supportedCodecs)
            arr.array ~= JSONValue(c);
        o["supportedCodecs"] = arr;
        o["fallback"] = JSONValue(fallback.length ? fallback : "cpu");
        if (initError.length)
            o["initError"] = JSONValue(initError);
        return o;
    }
}

private enum int CL_SUCCESS = 0;
private enum uint CL_PLATFORM_NAME = 0x0902;
private enum ulong CL_DEVICE_TYPE_GPU = 1UL << 2;
private enum uint CL_DEVICE_NAME = 0x102B;
private enum ulong CL_MEM_WRITE_ONLY = 1UL << 1;
private enum ulong CL_MEM_READ_ONLY = 1UL << 2;
private enum ulong CL_MEM_COPY_HOST_PTR = 1UL << 5;
private enum uint CL_PROGRAM_BUILD_LOG = 0x1183;

private alias cl_int = int;
private alias cl_uint = uint;
private alias cl_ulong = ulong;
private alias cl_bool = uint;
private alias cl_platform_id = void*;
private alias cl_device_id = void*;
private alias cl_context = void*;
private alias cl_command_queue = void*;
private alias cl_program = void*;
private alias cl_kernel = void*;
private alias cl_mem = void*;
private alias cl_mem_flags = ulong;
private alias cl_command_queue_properties = ulong;
private alias cl_event = void*;

version (Windows)
{
    private extern (Windows) @nogc nothrow
    {
        alias FnClGetPlatformIDs = cl_int function(cl_uint, cl_platform_id*, cl_uint*);
        alias FnClGetPlatformInfo = cl_int function(cl_platform_id, cl_uint, size_t, void*, size_t*);
        alias FnClGetDeviceIDs = cl_int function(cl_platform_id, cl_ulong, cl_uint, cl_device_id*, cl_uint*);
        alias FnClGetDeviceInfo = cl_int function(cl_device_id, cl_uint, size_t, void*, size_t*);
        alias FnClCreateContext = cl_context function(const(ptrdiff_t)*, cl_uint, const(cl_device_id)*, void*, void*, cl_int*);
        alias FnClReleaseContext = cl_int function(cl_context);
        alias FnClCreateCommandQueue = cl_command_queue function(cl_context, cl_device_id, cl_command_queue_properties, cl_int*);
        alias FnClReleaseCommandQueue = cl_int function(cl_command_queue);
        alias FnClCreateProgramWithSource = cl_program function(cl_context, cl_uint, const(char*)*, const(size_t)*, cl_int*);
        alias FnClBuildProgram = cl_int function(cl_program, cl_uint, const(cl_device_id)*, const(char)*, void*, void*);
        alias FnClGetProgramBuildInfo = cl_int function(cl_program, cl_device_id, cl_uint, size_t, void*, size_t*);
        alias FnClReleaseProgram = cl_int function(cl_program);
        alias FnClCreateKernel = cl_kernel function(cl_program, const(char)*, cl_int*);
        alias FnClReleaseKernel = cl_int function(cl_kernel);
        alias FnClCreateBuffer = cl_mem function(cl_context, cl_mem_flags, size_t, void*, cl_int*);
        alias FnClReleaseMemObject = cl_int function(cl_mem);
        alias FnClSetKernelArg = cl_int function(cl_kernel, cl_uint, size_t, const(void)*);
        alias FnClEnqueueNDRangeKernel = cl_int function(cl_command_queue, cl_kernel, cl_uint, const(size_t)*, const(size_t)*, const(size_t)*, cl_uint, const(cl_event)*, cl_event*);
        alias FnClEnqueueReadBuffer = cl_int function(cl_command_queue, cl_mem, cl_bool, size_t, size_t, void*, cl_uint, const(cl_event)*, cl_event*);
        alias FnClFinish = cl_int function(cl_command_queue);
    }
}
else
{
    private extern (C) @nogc nothrow
    {
        alias FnClGetPlatformIDs = cl_int function(cl_uint, cl_platform_id*, cl_uint*);
        alias FnClGetPlatformInfo = cl_int function(cl_platform_id, cl_uint, size_t, void*, size_t*);
        alias FnClGetDeviceIDs = cl_int function(cl_platform_id, cl_ulong, cl_uint, cl_device_id*, cl_uint*);
        alias FnClGetDeviceInfo = cl_int function(cl_device_id, cl_uint, size_t, void*, size_t*);
        alias FnClCreateContext = cl_context function(const(ptrdiff_t)*, cl_uint, const(cl_device_id)*, void*, void*, cl_int*);
        alias FnClReleaseContext = cl_int function(cl_context);
        alias FnClCreateCommandQueue = cl_command_queue function(cl_context, cl_device_id, cl_command_queue_properties, cl_int*);
        alias FnClReleaseCommandQueue = cl_int function(cl_command_queue);
        alias FnClCreateProgramWithSource = cl_program function(cl_context, cl_uint, const(char*)*, const(size_t)*, cl_int*);
        alias FnClBuildProgram = cl_int function(cl_program, cl_uint, const(cl_device_id)*, const(char)*, void*, void*);
        alias FnClGetProgramBuildInfo = cl_int function(cl_program, cl_device_id, cl_uint, size_t, void*, size_t*);
        alias FnClReleaseProgram = cl_int function(cl_program);
        alias FnClCreateKernel = cl_kernel function(cl_program, const(char)*, cl_int*);
        alias FnClReleaseKernel = cl_int function(cl_kernel);
        alias FnClCreateBuffer = cl_mem function(cl_context, cl_mem_flags, size_t, void*, cl_int*);
        alias FnClReleaseMemObject = cl_int function(cl_mem);
        alias FnClSetKernelArg = cl_int function(cl_kernel, cl_uint, size_t, const(void)*);
        alias FnClEnqueueNDRangeKernel = cl_int function(cl_command_queue, cl_kernel, cl_uint, const(size_t)*, const(size_t)*, const(size_t)*, cl_uint, const(cl_event)*, cl_event*);
        alias FnClEnqueueReadBuffer = cl_int function(cl_command_queue, cl_mem, cl_bool, size_t, size_t, void*, cl_uint, const(cl_event)*, cl_event*);
        alias FnClFinish = cl_int function(cl_command_queue);
    }
}

private enum string LZ4_OPENCL_KERNEL = q{
__kernel void lz4_decompress_safe_batch(
    __global const uchar* srcBuf,
    __global const uint*  srcOffsets,
    __global const uint*  srcSizes,
    __global uchar*       dstBuf,
    __global const uint*  dstOffsets,
    __global const uint*  dstCaps,
    __global int*         outStatus,
    const uint            itemCount)
{
    uint gid = get_global_id(0);
    if (gid >= itemCount)
        return;

    uint ip = 0;
    uint op = 0;
    uint iend = srcSizes[gid];
    uint oend = dstCaps[gid];

    __global const uchar* src = srcBuf + srcOffsets[gid];
    __global uchar* dst = dstBuf + dstOffsets[gid];

    if (iend == 0 && oend == 0)
    {
        outStatus[gid] = 0;
        return;
    }

    for (;;)
    {
        if (ip >= iend)
        {
            outStatus[gid] = -1;
            return;
        }
        uchar token = src[ip++];

        uint litLen = (uint)((token >> 4) & 0x0F);
        if (litLen == 15)
        {
            uchar s;
            do
            {
                if (ip >= iend)
                {
                    outStatus[gid] = -2;
                    return;
                }
                s = src[ip++];
                if (litLen > 0xFFFFFFFFu - (uint)s)
                {
                    outStatus[gid] = -2;
                    return;
                }
                litLen += (uint)s;
            }
            while (s == 255);
        }

        if (litLen > iend - ip || litLen > oend - op)
        {
            outStatus[gid] = -3;
            return;
        }

        for (uint k = 0; k < litLen; k++)
            dst[op + k] = src[ip + k];
        ip += litLen;
        op += litLen;

        if (ip == iend)
            break;

        if (iend - ip < 2)
        {
            outStatus[gid] = -4;
            return;
        }
        uint offset = (uint)src[ip] | ((uint)src[ip + 1] << 8);
        ip += 2;
        if (offset == 0 || offset > op)
        {
            outStatus[gid] = -4;
            return;
        }

        uint matchLen = (uint)(token & 0x0F);
        if (matchLen == 15)
        {
            uchar s;
            do
            {
                if (ip >= iend)
                {
                    outStatus[gid] = -5;
                    return;
                }
                s = src[ip++];
                if (matchLen > 0xFFFFFFFFu - (uint)s)
                {
                    outStatus[gid] = -5;
                    return;
                }
                matchLen += (uint)s;
            }
            while (s == 255);
        }
        if (matchLen > 0xFFFFFFFFu - 4u)
        {
            outStatus[gid] = -5;
            return;
        }
        matchLen += 4u;

        if (matchLen > oend - op)
        {
            outStatus[gid] = -6;
            return;
        }

        uint matchPos = op - offset;
        for (uint k = 0; k < matchLen; k++)
            dst[op + k] = dst[matchPos + k];
        op += matchLen;
    }

    outStatus[gid] = (int)op;
}
};

private struct OpenClState
{
    bool initialized;
    bool ready;
    string initError;
    string platformName;
    string deviceName;
    string vendorCompHint;

    void* handle;
    cl_platform_id platform;
    cl_device_id device;
    cl_context context;
    cl_command_queue queue;
    cl_program program;
    cl_kernel kernel;

    FnClGetPlatformIDs getPlatformIDs;
    FnClGetPlatformInfo getPlatformInfo;
    FnClGetDeviceIDs getDeviceIDs;
    FnClGetDeviceInfo getDeviceInfo;
    FnClCreateContext createContext;
    FnClReleaseContext releaseContext;
    FnClCreateCommandQueue createCommandQueue;
    FnClReleaseCommandQueue releaseCommandQueue;
    FnClCreateProgramWithSource createProgramWithSource;
    FnClBuildProgram buildProgram;
    FnClGetProgramBuildInfo getProgramBuildInfo;
    FnClReleaseProgram releaseProgram;
    FnClCreateKernel createKernel;
    FnClReleaseKernel releaseKernel;
    FnClCreateBuffer createBuffer;
    FnClReleaseMemObject releaseMemObject;
    FnClSetKernelArg setKernelArg;
    FnClEnqueueNDRangeKernel enqueueNDRangeKernel;
    FnClEnqueueReadBuffer enqueueReadBuffer;
    FnClFinish finish;
}

private __gshared Mutex gGpuMutex;
private __gshared OpenClState gCl;

shared static this()
{
    gGpuMutex = new Mutex();
}

private void* openSharedLib(string path) @trusted nothrow
{
    version (Windows)
    {
        import core.sys.windows.windows : LoadLibraryA;
        try
            return cast(void*) LoadLibraryA(path.toStringz);
        catch (Exception)
            return null;
    }
    else version (Posix)
    {
        import core.sys.posix.dlfcn : dlopen, RTLD_LAZY;
        try
            return dlopen(path.toStringz, RTLD_LAZY);
        catch (Exception)
            return null;
    }
    else
        return null;
}

private void* loadSymbol(void* handle, const(char)* name) @trusted nothrow
{
    version (Windows)
    {
        import core.sys.windows.windows : GetProcAddress, HMODULE;
        return cast(void*) GetProcAddress(cast(HMODULE) handle, name);
    }
    else version (Posix)
    {
        import core.sys.posix.dlfcn : dlsym;
        return dlsym(handle, name);
    }
    else
        return null;
}

private string[] candidateOpenClLibs() @trusted
{
    string[] list;
    auto envLib = environment.get("HARNESS_OPENCL_LIB", "").strip;
    if (envLib.length)
        list ~= envLib;
    version (Windows)
        list ~= "OpenCL.dll";
    else version (OSX)
        list ~= "/System/Library/Frameworks/OpenCL.framework/OpenCL";
    else
    {
        list ~= "libOpenCL.so.1";
        list ~= "libOpenCL.so";
    }
    return list;
}

private string probeVendorCompLibs() @trusted
{
    version (Windows)
        string[] candidates = ["nvcomp64_4.dll", "nvcomp64_3.dll", "nvcomp.dll", "hipcomp.dll"];
    else
        string[] candidates = ["libnvcomp.so", "libhipcomp.so"];

    foreach (c; candidates)
    {
        auto h = openSharedLib(c);
        if (h !is null)
            return c;
    }
    return "";
}

private string readClInfoStr(FnClGetPlatformInfo fnP, cl_platform_id plat,
    FnClGetDeviceInfo fnD, cl_device_id dev, cl_uint param, bool isDev) @trusted
{
    char[512] buf;
    size_t ret = 0;
    cl_int rc = isDev
        ? fnD(dev, param, buf.length, buf.ptr, &ret)
        : fnP(plat, param, buf.length, buf.ptr, &ret);
    if (rc != CL_SUCCESS || ret == 0)
        return "";
    size_t len = ret > buf.length ? buf.length : ret;
    if (len > 0 && buf[len - 1] == '\0')
        len--;
    return cast(string) buf[0 .. len].idup;
}

private void ensureGpuInit() @trusted
{
    if (gGpuMutex is null)
        gGpuMutex = new Mutex();
    synchronized (gGpuMutex)
    {
        if (gCl.initialized)
            return;
        gCl.initialized = true;
        gCl.vendorCompHint = probeVendorCompLibs();

        void* h = null;
        foreach (cand; candidateOpenClLibs())
        {
            h = openSharedLib(cand);
            if (h !is null)
                break;
        }
        if (h is null)
        {
            gCl.initError = "OpenCL runtime not found";
            return;
        }

        gCl.handle = h;
        gCl.getPlatformIDs = cast(FnClGetPlatformIDs) loadSymbol(h, "clGetPlatformIDs");
        gCl.getPlatformInfo = cast(FnClGetPlatformInfo) loadSymbol(h, "clGetPlatformInfo");
        gCl.getDeviceIDs = cast(FnClGetDeviceIDs) loadSymbol(h, "clGetDeviceIDs");
        gCl.getDeviceInfo = cast(FnClGetDeviceInfo) loadSymbol(h, "clGetDeviceInfo");
        gCl.createContext = cast(FnClCreateContext) loadSymbol(h, "clCreateContext");
        gCl.releaseContext = cast(FnClReleaseContext) loadSymbol(h, "clReleaseContext");
        gCl.createCommandQueue = cast(FnClCreateCommandQueue) loadSymbol(h, "clCreateCommandQueue");
        gCl.releaseCommandQueue = cast(FnClReleaseCommandQueue) loadSymbol(h, "clReleaseCommandQueue");
        gCl.createProgramWithSource = cast(FnClCreateProgramWithSource) loadSymbol(h, "clCreateProgramWithSource");
        gCl.buildProgram = cast(FnClBuildProgram) loadSymbol(h, "clBuildProgram");
        gCl.getProgramBuildInfo = cast(FnClGetProgramBuildInfo) loadSymbol(h, "clGetProgramBuildInfo");
        gCl.releaseProgram = cast(FnClReleaseProgram) loadSymbol(h, "clReleaseProgram");
        gCl.createKernel = cast(FnClCreateKernel) loadSymbol(h, "clCreateKernel");
        gCl.releaseKernel = cast(FnClReleaseKernel) loadSymbol(h, "clReleaseKernel");
        gCl.createBuffer = cast(FnClCreateBuffer) loadSymbol(h, "clCreateBuffer");
        gCl.releaseMemObject = cast(FnClReleaseMemObject) loadSymbol(h, "clReleaseMemObject");
        gCl.setKernelArg = cast(FnClSetKernelArg) loadSymbol(h, "clSetKernelArg");
        gCl.enqueueNDRangeKernel = cast(FnClEnqueueNDRangeKernel) loadSymbol(h, "clEnqueueNDRangeKernel");
        gCl.enqueueReadBuffer = cast(FnClEnqueueReadBuffer) loadSymbol(h, "clEnqueueReadBuffer");
        gCl.finish = cast(FnClFinish) loadSymbol(h, "clFinish");

        if (gCl.getPlatformIDs is null || gCl.getDeviceIDs is null ||
            gCl.createContext is null || gCl.createCommandQueue is null ||
            gCl.createProgramWithSource is null || gCl.buildProgram is null ||
            gCl.createKernel is null || gCl.createBuffer is null ||
            gCl.setKernelArg is null || gCl.enqueueNDRangeKernel is null ||
            gCl.enqueueReadBuffer is null || gCl.finish is null ||
            gCl.releaseMemObject is null)
        {
            gCl.initError = "OpenCL library is missing required entry points";
            return;
        }

        cl_uint numPlatforms = 0;
        if (gCl.getPlatformIDs(0, null, &numPlatforms) != CL_SUCCESS || numPlatforms == 0)
        {
            gCl.initError = "No OpenCL platforms available";
            return;
        }

        auto platforms = new cl_platform_id[numPlatforms];
        if (gCl.getPlatformIDs(numPlatforms, platforms.ptr, &numPlatforms) != CL_SUCCESS)
        {
            gCl.initError = "clGetPlatformIDs failed";
            return;
        }

        cl_platform_id chosenPlat = null;
        cl_device_id chosenDev = null;
        foreach (p; platforms)
        {
            cl_uint numDevs = 0;
            if (gCl.getDeviceIDs(p, CL_DEVICE_TYPE_GPU, 0, null, &numDevs) == CL_SUCCESS && numDevs > 0)
            {
                auto devs = new cl_device_id[numDevs];
                if (gCl.getDeviceIDs(p, CL_DEVICE_TYPE_GPU, numDevs, devs.ptr, &numDevs) == CL_SUCCESS && numDevs > 0)
                {
                    chosenPlat = p;
                    chosenDev = devs[0];
                    break;
                }
            }
        }
        if (chosenDev is null)
        {
            gCl.initError = "No OpenCL GPU device available";
            return;
        }

        gCl.platform = chosenPlat;
        gCl.device = chosenDev;
        gCl.platformName = readClInfoStr(gCl.getPlatformInfo, chosenPlat, gCl.getDeviceInfo, chosenDev, CL_PLATFORM_NAME, false);
        gCl.deviceName = readClInfoStr(gCl.getPlatformInfo, chosenPlat, gCl.getDeviceInfo, chosenDev, CL_DEVICE_NAME, true);

        cl_int err = 0;
        gCl.context = gCl.createContext(null, 1, &chosenDev, null, null, &err);
        if (err != CL_SUCCESS || gCl.context is null)
        {
            gCl.initError = format("clCreateContext failed (%s)", err);
            return;
        }

        gCl.queue = gCl.createCommandQueue(gCl.context, chosenDev, 0, &err);
        if (err != CL_SUCCESS || gCl.queue is null)
        {
            gCl.initError = format("clCreateCommandQueue failed (%s)", err);
            return;
        }

        const(char)* srcPtr = LZ4_OPENCL_KERNEL.ptr;
        size_t srcLen = LZ4_OPENCL_KERNEL.length;
        gCl.program = gCl.createProgramWithSource(gCl.context, 1, &srcPtr, &srcLen, &err);
        if (err != CL_SUCCESS || gCl.program is null)
        {
            gCl.initError = format("clCreateProgramWithSource failed (%s)", err);
            return;
        }

        err = gCl.buildProgram(gCl.program, 1, &chosenDev, "", null, null);
        if (err != CL_SUCCESS)
        {
            char[2048] logBuf;
            size_t logLen = 0;
            if (gCl.getProgramBuildInfo !is null)
                gCl.getProgramBuildInfo(gCl.program, chosenDev, CL_PROGRAM_BUILD_LOG, logBuf.length, logBuf.ptr, &logLen);
            string logText = logLen > 0 ? cast(string) logBuf[0 .. logLen].idup.strip : "";
            gCl.initError = format("OpenCL kernel build failed (%s): %s", err, logText);
            return;
        }

        gCl.kernel = gCl.createKernel(gCl.program, "lz4_decompress_safe_batch", &err);
        if (err != CL_SUCCESS || gCl.kernel is null)
        {
            gCl.initError = format("clCreateKernel failed (%s)", err);
            return;
        }

        gCl.ready = true;
    }
}

/// Returns current GPU decompression capabilities and fallback status.
GpuDecompInfo gpuDecompInfo() @trusted
{
    ensureGpuInit();
    GpuDecompInfo info;
    info.fallback = "cpu";
    if (gCl.ready)
    {
        info.available = true;
        info.backend = "opencl";
        info.deviceName = gCl.deviceName;
        info.platformName = gCl.platformName;
        info.supportedCodecs = ["lz4"];
    }
    else
    {
        info.available = false;
        info.backend = "none";
        info.initError = gCl.initError;
    }
    return info;
}

/// Returns true if the GPU backend can decompress `codec`.
bool gpuCanDecompress(string codec) @trusted
{
    if (codec != "lz4")
        return false;
    ensureGpuInit();
    return gCl.ready;
}

/// Runs parallel OpenCL GPU `lz4_decompress_safe_batch` across all items.
/// Returns `true` only if every item decoded cleanly to its exact `rawSizes[i]`.
/// Otherwise returns `false` with `errorMsg` so callers cleanly fall back to CPU.
bool gpuDecompressLz4Batch(const(ubyte[])[] inputs, const(size_t)[] rawSizes,
    out ubyte[][] outputs, out string errorMsg) @trusted
{
    if (inputs.length != rawSizes.length)
    {
        errorMsg = "GPU LZ4 batch input/rawSizes length mismatch";
        return false;
    }
    if (inputs.length == 0)
    {
        outputs = null;
        return true;
    }

    ensureGpuInit();
    if (!gCl.ready)
    {
        errorMsg = gCl.initError.length ? gCl.initError : "OpenCL GPU backend unavailable";
        return false;
    }

    size_t count = inputs.length;
    auto srcOffsets = new uint[count];
    auto srcSizes = new uint[count];
    auto dstOffsets = new uint[count];
    auto dstCaps = new uint[count];

    size_t totalSrc = 0;
    size_t totalDst = 0;
    foreach (i; 0 .. count)
    {
        if (totalSrc > uint.max - inputs[i].length || totalDst > uint.max - rawSizes[i])
        {
            errorMsg = "GPU LZ4 batch exceeds 32-bit buffer limit";
            return false;
        }
        srcOffsets[i] = cast(uint) totalSrc;
        srcSizes[i] = cast(uint) inputs[i].length;
        totalSrc += inputs[i].length;

        dstOffsets[i] = cast(uint) totalDst;
        dstCaps[i] = cast(uint) rawSizes[i];
        totalDst += rawSizes[i];
    }

    auto srcFlat = new ubyte[totalSrc > 0 ? totalSrc : 1];
    foreach (i; 0 .. count)
        if (inputs[i].length)
            srcFlat[srcOffsets[i] .. srcOffsets[i] + inputs[i].length] = inputs[i][];

    auto dstFlat = new ubyte[totalDst > 0 ? totalDst : 1];
    auto statuses = new int[count];
    statuses[] = -99;

    synchronized (gGpuMutex)
    {
        cl_int err = 0;
        cl_mem dSrc = gCl.createBuffer(gCl.context, CL_MEM_READ_ONLY | CL_MEM_COPY_HOST_PTR,
            srcFlat.length, srcFlat.ptr, &err);
        if (err != CL_SUCCESS || dSrc is null)
        {
            errorMsg = format("clCreateBuffer(src) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dSrc);

        cl_mem dSrcOff = gCl.createBuffer(gCl.context, CL_MEM_READ_ONLY | CL_MEM_COPY_HOST_PTR,
            srcOffsets.length * uint.sizeof, srcOffsets.ptr, &err);
        if (err != CL_SUCCESS || dSrcOff is null)
        {
            errorMsg = format("clCreateBuffer(srcOff) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dSrcOff);

        cl_mem dSrcSz = gCl.createBuffer(gCl.context, CL_MEM_READ_ONLY | CL_MEM_COPY_HOST_PTR,
            srcSizes.length * uint.sizeof, srcSizes.ptr, &err);
        if (err != CL_SUCCESS || dSrcSz is null)
        {
            errorMsg = format("clCreateBuffer(srcSz) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dSrcSz);

        cl_mem dDst = gCl.createBuffer(gCl.context, CL_MEM_WRITE_ONLY,
            dstFlat.length, null, &err);
        if (err != CL_SUCCESS || dDst is null)
        {
            errorMsg = format("clCreateBuffer(dst) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dDst);

        cl_mem dDstOff = gCl.createBuffer(gCl.context, CL_MEM_READ_ONLY | CL_MEM_COPY_HOST_PTR,
            dstOffsets.length * uint.sizeof, dstOffsets.ptr, &err);
        if (err != CL_SUCCESS || dDstOff is null)
        {
            errorMsg = format("clCreateBuffer(dstOff) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dDstOff);

        cl_mem dDstCap = gCl.createBuffer(gCl.context, CL_MEM_READ_ONLY | CL_MEM_COPY_HOST_PTR,
            dstCaps.length * uint.sizeof, dstCaps.ptr, &err);
        if (err != CL_SUCCESS || dDstCap is null)
        {
            errorMsg = format("clCreateBuffer(dstCap) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dDstCap);

        cl_mem dStatus = gCl.createBuffer(gCl.context, CL_MEM_WRITE_ONLY,
            statuses.length * int.sizeof, null, &err);
        if (err != CL_SUCCESS || dStatus is null)
        {
            errorMsg = format("clCreateBuffer(status) failed (%s)", err);
            return false;
        }
        scope (exit) gCl.releaseMemObject(dStatus);

        uint itemCountU32 = cast(uint) count;
        err |= gCl.setKernelArg(gCl.kernel, 0, cl_mem.sizeof, &dSrc);
        err |= gCl.setKernelArg(gCl.kernel, 1, cl_mem.sizeof, &dSrcOff);
        err |= gCl.setKernelArg(gCl.kernel, 2, cl_mem.sizeof, &dSrcSz);
        err |= gCl.setKernelArg(gCl.kernel, 3, cl_mem.sizeof, &dDst);
        err |= gCl.setKernelArg(gCl.kernel, 4, cl_mem.sizeof, &dDstOff);
        err |= gCl.setKernelArg(gCl.kernel, 5, cl_mem.sizeof, &dDstCap);
        err |= gCl.setKernelArg(gCl.kernel, 6, cl_mem.sizeof, &dStatus);
        err |= gCl.setKernelArg(gCl.kernel, 7, uint.sizeof, &itemCountU32);
        if (err != CL_SUCCESS)
        {
            errorMsg = format("clSetKernelArg failed (%s)", err);
            return false;
        }

        size_t globalSize = count;
        err = gCl.enqueueNDRangeKernel(gCl.queue, gCl.kernel, 1, null, &globalSize, null, 0, null, null);
        if (err != CL_SUCCESS)
        {
            errorMsg = format("clEnqueueNDRangeKernel failed (%s)", err);
            return false;
        }

        err = gCl.finish(gCl.queue);
        if (err != CL_SUCCESS)
        {
            errorMsg = format("clFinish failed (%s)", err);
            return false;
        }

        err = gCl.enqueueReadBuffer(gCl.queue, dStatus, 1, 0, statuses.length * int.sizeof, statuses.ptr, 0, null, null);
        if (err != CL_SUCCESS)
        {
            errorMsg = format("clEnqueueReadBuffer(status) failed (%s)", err);
            return false;
        }

        if (totalDst > 0)
        {
            err = gCl.enqueueReadBuffer(gCl.queue, dDst, 1, 0, totalDst, dstFlat.ptr, 0, null, null);
            if (err != CL_SUCCESS)
            {
                errorMsg = format("clEnqueueReadBuffer(dst) failed (%s)", err);
                return false;
            }
        }
    }

    outputs = new ubyte[][count];
    foreach (i; 0 .. count)
    {
        if (statuses[i] < 0 || cast(size_t) statuses[i] != rawSizes[i])
        {
            errorMsg = format("GPU LZ4 kernel item %s status=%s expected=%s", i, statuses[i], rawSizes[i]);
            outputs = null;
            return false;
        }
        auto slice = new ubyte[rawSizes[i]];
        if (rawSizes[i] > 0)
            slice[] = dstFlat[dstOffsets[i] .. dstOffsets[i] + rawSizes[i]];
        outputs[i] = slice;
    }
    return true;
}
