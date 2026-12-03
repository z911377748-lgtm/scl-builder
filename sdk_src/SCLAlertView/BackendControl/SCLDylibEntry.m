//
//  SCLDylibEntry.m
//  SCLAlertView - dylib 构造入口 + AirIPCC v1.3 激活校验补丁引擎
//
//  __attribute__((constructor)) 让 dylib 被 dlopen / 注入 (DYLD_INSERT_LIBRARIES /
//  insert_dylib / Frida) 时自动执行。
//
//  本文件包含两部分：
//    [A] 激活校验补丁引擎 —— 运行时改写主二进制 __text 的 14 处指令
//    [B] Swift 桥接调用 ——— 拉起弹窗模块
//
//  [A] 必须在 [B] 之前完成：补丁装不上就不弹窗，弹窗模块被摘掉就不装补丁，
//  两者互为前置，形成双向绑定。
//
//  本文件由 worker.py 用 clang 单独编译成 .o 后与 Swift 目标链接，
//  因此不需要修改 swiftc 参数，也不需要新增源文件。
//

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <string.h>
#import <stdio.h>
#import <stdint.h>
#import <libkern/OSCacheControl.h>

// ═══════════════════════════════════════════════════════════════
// [A] 激活校验补丁引擎
// ═══════════════════════════════════════════════════════════════

// ── 补丁点定义 ──────────────────────────────────────────────────
// 全部是「原地改写 __text 里的 4 字节指令」：
//   b.hs/b.cs  -> b        长度门无条件成立
//   b.eq       -> b        比较门无条件成立
//   mov w0,#18 -> b <成功> 门后紧跟的错误块入口改道
//
// Swift 层每处 8 字节（2 条指令）：
//   stp x28,x27,[sp,#-0x60]! -> mov w0,#1
//   stp x26,x25,[sp,#0x10]   -> ret

typedef struct {
    uint64_t addr;
    uint32_t expect;
    uint32_t patch;
    const char *tag;
} scl_patch_site;

// B 指令编码
#define SCL_B(from, to) \
    (0x14000000u | ((((uint32_t)((int64_t)(to) - (int64_t)(from))) >> 2) & 0x03FFFFFFu))

#define SCL_TEXT_VA    0x100004000ULL
#define SCL_TEXT_SIZE  0x530000ULL
#define SCL_PREFS_BASE 0x100000000ULL

static const scl_patch_site SCL_SITES[] = {
    // ── export_wait_import ───────────────────────────────────
    { 0x1001EF0A4ULL, 0x54000462u, SCL_B(0x1001EF0A4, 0x1001EF130), "ewi/len>=12" },
    { 0x1001EF0A8ULL, 0x52800240u, SCL_B(0x1001EF0A8, 0x1001EF130), "ewi/errA" },
    { 0x1001EF1E0ULL, 0x54000240u, SCL_B(0x1001EF1E0, 0x1001EF228), "ewi/cmp" },
    { 0x1001EF1E4ULL, 0x52800240u, SCL_B(0x1001EF1E4, 0x1001EF228), "ewi/errB" },
    // ── write_symlinks ───────────────────────────────────────
    { 0x1001F2A84ULL, 0x54000462u, SCL_B(0x1001F2A84, 0x1001F2B10), "wsl/len>=6" },
    { 0x1001F2A88ULL, 0x52800240u, SCL_B(0x1001F2A88, 0x1001F2B10), "wsl/errA" },
    { 0x1001F2BC0ULL, 0x54000240u, SCL_B(0x1001F2BC0, 0x1001F2C08), "wsl/cmp" },
    { 0x1001F2BC4ULL, 0x52800240u, SCL_B(0x1001F2BC4, 0x1001F2C08), "wsl/errB" },
    // ── write_plist_from_overlay ─────────────────────────────
    { 0x1001F4924ULL, 0x54000482u, SCL_B(0x1001F4924, 0x1001F49B4), "wpl/len>=15" },
    { 0x1001F4928ULL, 0x52800240u, SCL_B(0x1001F4928, 0x1001F49B4), "wpl/errA" },
    { 0x1001F4A48ULL, 0x54000260u, SCL_B(0x1001F4A48, 0x1001F4A94), "wpl/cmp" },
    { 0x1001F4A4CULL, 0x52800240u, SCL_B(0x1001F4A4C, 0x1001F4A94), "wpl/errB" },
};

#define SCL_SITE_COUNT (sizeof(SCL_SITES) / sizeof(SCL_SITES[0]))

// Swift 层：8 字节双指令
#define SCL_MOV_W0_1 0x52800020u   // mov w0, #1
#define SCL_RET      0xD65F03C0u   // ret

typedef struct {
    uint64_t addr;
    uint32_t expect0;
    uint32_t expect1;
    const char *tag;
} scl_sw_site;

static const scl_sw_site SCL_SW_SITES[] = {
    { 0x100022070ULL, 0xA9BA6FFCu, 0xA90167FAu, "verifyActivationFormat" },
    { 0x100022740ULL, 0xA9BA6FFCu, 0xA90167FAu, "canRunFullSequence" },
};

#define SCL_SW_SITE_COUNT (sizeof(SCL_SW_SITES) / sizeof(SCL_SW_SITES[0]))

// ── 运行时状态（弹窗模块通过这两个函数读取，构成绑定）───────────
static volatile int scl_patch_state = 0;   // 0=未试 1=成功 2=失败
static volatile int scl_patch_ok    = 0;   // 命中数
static volatile int scl_patch_bad   = 0;   // 失败数
static uint64_t     scl_slide       = 0;

#define SCL_ST_UNSET     0
#define SCL_ST_INSTALLED 1
#define SCL_ST_FAILED    2

// ── dyld ────────────────────────────────────────────────────────
// 声明来自 <mach-o/dyld.h>，此处不重复 extern

static int scl_locate_slide(void) {
    uint32_t i, n = _dyld_image_count();
    for (i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || strlen(name) < 7) continue;
        if (!strstr(name, "AirIPCC.app/AirIPCC")) continue;
        const void *hdr = _dyld_get_image_header(i);
        if (!hdr) continue;
        scl_slide = (uint64_t)(uintptr_t)hdr - SCL_PREFS_BASE;
        NSLog(@"[SCLPatch] 主镜像 %s slide=%#llx", name, (unsigned long long)scl_slide);
        return 1;
    }
    // 回退：image 0
    const void *hdr = _dyld_get_image_header(0);
    if (hdr) {
        scl_slide = (uint64_t)(uintptr_t)hdr - SCL_PREFS_BASE;
        NSLog(@"[SCLPatch] 回退 image0 slide=%#llx", (unsigned long long)scl_slide);
        return 1;
    }
    return 0;
}

static int scl_set_prot(uint64_t start, uint64_t len, vm_prot_t prot) {
    const uint64_t page = 0x4000ULL;   // arm64 iOS 16KB 页
    uint64_t s = start & ~(page - 1);
    uint64_t e = (start + len + page - 1) & ~(page - 1);
    kern_return_t kr = mach_vm_protect(mach_task_self(), s, e - s, 0, prot);
    if (kr != KERN_SUCCESS) {
        NSLog(@"[SCLPatch] mach_vm_protect(%#llx, %#llx) 失败 kr=%d",
              (unsigned long long)s, (unsigned long long)(e - s), kr);
        return 0;
    }
    return 1;
}

// 返回 1=安装成功 0=失败
static int scl_install_patches(void) {
    int i, n = (int)SCL_SITE_COUNT;
    int bad = 0;

    if (!scl_locate_slide()) {
        NSLog(@"[SCLPatch] 定位主镜像失败");
        scl_patch_bad = 1;
        return 0;
    }

    // ── 预检（零写入）────────────────────────────────────────
    for (i = 0; i < n; i++) {
        uint64_t va = SCL_SITES[i].addr + scl_slide;
        uint32_t cur = *(volatile uint32_t *)(uintptr_t)va;
        if (cur != SCL_SITES[i].expect) {
            NSLog(@"[SCLPatch] 预检失败 %s @%#llx exp=%08x got=%08x",
                  SCL_SITES[i].tag, (unsigned long long)va,
                  (unsigned)SCL_SITES[i].expect, (unsigned)cur);
            bad++;
        }
    }
    for (i = 0; i < (int)SCL_SW_SITE_COUNT; i++) {
        uint64_t va = SCL_SW_SITES[i].addr + scl_slide;
        uint32_t c0 = *(volatile uint32_t *)(uintptr_t)va;
        uint32_t c1 = *(volatile uint32_t *)(uintptr_t)(va + 4);
        if (c0 != SCL_SW_SITES[i].expect0 || c1 != SCL_SW_SITES[i].expect1) {
            NSLog(@"[SCLPatch] 预检失败 %s got %08x %08x",
                  SCL_SW_SITES[i].tag, (unsigned)c0, (unsigned)c1);
            bad++;
        }
    }
    if (bad) {
        NSLog(@"[SCLPatch] %d 处不匹配 —— 不是 v1.3 build 1.3，放弃", bad);
        scl_patch_bad = bad;
        return 0;
    }
    NSLog(@"[SCLPatch] 预检通过：Rust %d + Swift %d", n, (int)SCL_SW_SITE_COUNT);

    // ── 改 __text 可写 ───────────────────────────────────────
    if (!scl_set_prot(SCL_TEXT_VA + scl_slide, SCL_TEXT_SIZE,
                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) {
        NSLog(@"[SCLPatch] __text 改可写失败（可能开了 Hardened Runtime）");
        return 0;
    }

    // ── 写入 ─────────────────────────────────────────────────
    for (i = 0; i < n; i++) {
        uint64_t va = SCL_SITES[i].addr + scl_slide;
        *(volatile uint32_t *)(uintptr_t)va = SCL_SITES[i].patch;
    }
    for (i = 0; i < (int)SCL_SW_SITE_COUNT; i++) {
        uint64_t va = SCL_SW_SITES[i].addr + scl_slide;
        *(volatile uint32_t *)(uintptr_t)va       = SCL_MOV_W0_1;
        *(volatile uint32_t *)(uintptr_t)(va + 4) = SCL_RET;
    }

    sys_icache_invalidate((void *)(uintptr_t)(SCL_TEXT_VA + scl_slide),
                          (size_t)SCL_TEXT_SIZE);

    // ── 恢复只读可执行 ───────────────────────────────────────
    scl_set_prot(SCL_TEXT_VA + scl_slide, SCL_TEXT_SIZE,
                 VM_PROT_READ | VM_PROT_EXECUTE);

    // ── 回读校验 ─────────────────────────────────────────────
    int okc = 0, badc = 0;
    for (i = 0; i < n; i++) {
        uint64_t va = SCL_SITES[i].addr + scl_slide;
        uint32_t cur = *(volatile uint32_t *)(uintptr_t)va;
        if (cur == SCL_SITES[i].patch) okc++;
        else { NSLog(@"[SCLPatch] 回读失败 %s got=%08x", SCL_SITES[i].tag, (unsigned)cur); badc++; }
    }
    for (i = 0; i < (int)SCL_SW_SITE_COUNT; i++) {
        uint64_t va = SCL_SW_SITES[i].addr + scl_slide;
        uint32_t c0 = *(volatile uint32_t *)(uintptr_t)va;
        uint32_t c1 = *(volatile uint32_t *)(uintptr_t)(va + 4);
        if (c0 == SCL_MOV_W0_1 && c1 == SCL_RET) okc++;
        else { NSLog(@"[SCLPatch] 回读失败 %s got=%08x %08x", SCL_SW_SITES[i].tag,
                     (unsigned)c0, (unsigned)c1); badc++; }
    }
    scl_patch_ok  = okc;
    scl_patch_bad = badc;

    if (badc) {
        NSLog(@"[SCLPatch] 回读失败 %d 处（页被 COW 拆分？）", badc);
        return 0;
    }
    NSLog(@"[SCLPatch] 安装成功 %d/%d", okc, n + (int)SCL_SW_SITE_COUNT);
    return 1;
}

// ── 对外查询（弹窗模块与宿主可调）───────────────────────────────
// visibility("default")：确保即使编译时加了 -fvisibility=hidden，
//   这些符号依然导出，Swift 侧的 @_silgen_name 才链接得到。
// used：防止被当作未引用代码优化掉。
#define SCL_EXPORT __attribute__((used, visibility("default")))

SCL_EXPORT int SCLActivationPatchInstalled(void);
SCL_EXPORT int SCLActivationPatchOkCount(void);
SCL_EXPORT int SCLActivationPatchBadCount(void);
SCL_EXPORT int SCLActivationPatchInstall(void);

SCL_EXPORT int SCLActivationPatchInstalled(void) { return scl_patch_state == SCL_ST_INSTALLED; }
SCL_EXPORT int SCLActivationPatchOkCount(void)   { return scl_patch_ok; }
SCL_EXPORT int SCLActivationPatchBadCount(void)  { return scl_patch_bad; }

// 主动安装（幂等）。宿主或弹窗模块可重复调用。
SCL_EXPORT int SCLActivationPatchInstall(void) {
    if (scl_patch_state != SCL_ST_UNSET) {
        return scl_patch_state == SCL_ST_INSTALLED;
    }
    if (scl_install_patches()) {
        scl_patch_state = SCL_ST_INSTALLED;
        return 1;
    }
    scl_patch_state = SCL_ST_FAILED;
    return 0;
}

// ═══════════════════════════════════════════════════════════════
// [B] Swift 桥接调用
// ═══════════════════════════════════════════════════════════════

__attribute__((constructor)) static void scl_dylib_entry(void) {
    @autoreleasepool {
        NSLog(@"[SCLDylib] constructor 已触发（dylib 已被加载）");

        // ── 先装补丁 ─────────────────────────────────────────
        // 刻意放在弹窗之前：补丁是核心功能，弹窗只是门面。
        // 装不上就让用户看到「补丁未生效」而不是静默失败。
        int patched = SCLActivationPatchInstall();
        NSLog(@"[SCLDylib] 激活补丁: %@ (ok=%d bad=%d)",
              patched ? @"已安装" : @"未安装",
              SCLActivationPatchOkCount(), SCLActivationPatchBadCount());

        // ── 再拉弹窗 ─────────────────────────────────────────
        Class bridge = NSClassFromString(@"SCLAlertView.SCLDylibBridge");
        if (!bridge) bridge = NSClassFromString(@"SCLDylibBridge");

        if (!bridge) {
            NSLog(@"[SCLDylib] 未找到 SCLDylibBridge 类");
            return;
        }

        id cls = (id)bridge;
        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        if (![cls respondsToSelector:sharedSel]) {
            NSLog(@"[SCLDylib] SCLDylibBridge 缺少 sharedInstance");
            return;
        }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id inst = [cls performSelector:sharedSel];
        if (!inst) {
            NSLog(@"[SCLDylib] sharedInstance 返回 nil");
            return;
        }

        SEL startSel = NSSelectorFromString(@"start");
        if ([inst respondsToSelector:startSel]) {
            [inst performSelector:startSel];
        } else {
            NSLog(@"[SCLDylib] SCLDylibBridge 缺少 start");
        }
#pragma clang diagnostic pop
    }
}
