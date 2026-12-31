#!/usr/bin/env python3
#
# SPDX-License-Identifier: Apache-2.0
#
"""Marks the classes which the Zygote can initialize when it preloads them.

The first use of a class writes "initialized" into it, and every app gets its own copy of that page. If
the Zygote does it, all apps share it, and also the objects in its static fields. But AndroidX expects to
be in an app, so only code which always does the same may run in the Zygote. "+" is added to these classes:

1. Classes without a static initializer.
2. Classes whose static initializer only uses constants (also the ones in Build and Build.VERSION), its own
   fields and the few classes of Java and Android in ALLOWED.
3. Classes whose static initializer also uses other classes of the APK, if the same is true for all code
   which can run then: static initializers, constructors and methods, in as many steps as needed. This is
   how most of the Kotlin code looks: objects, companions, enums and top level properties.

All superclasses and interfaces with default methods must be fine too. Those of Android itself are if they
are in preloaded-classes. Classes which need each other for their initialization stay out: what they get
depends on which one comes first.

Classes of 2 and 3 also have to be in the list of the classes which SystemUI initializes (--initialize).
Without that, the Zygote would run code and keep objects which maybe no app needs.

The classes with "+" come first in the list, because ART keeps the order in the memory. One class which is
initialized later is enough to copy a page, so both kinds must not be mixed.

Java has no safe way to look that up at runtime: asking for <clinit> initializes the class.
"""

import argparse
import collections
import re
import struct
import sys
import zipfile

ACC_STATIC = 0x8
ACC_NATIVE = 0x100
ACC_INTERFACE = 0x200
ACC_ABSTRACT = 0x400
NO_INDEX = 0xffffffff

# Methods of Java and Android which only depend on their arguments, and don't need an app. The time, the
# language, system properties, threads, native memory and logs must not be here.
ALLOWED = re.compile('|'.join((
    r'Ljava/lang/(Object|Enum|Number|Throwable|\w*(Exception|Error));-><init>',
    r'Ljava/lang/Object;->(getClass|clone)',
    r'Ljava/lang/invoke/VarHandle;->storeStoreFence',
    r'Ljava/lang/Enum;->(ordinal|name|hashCode|equals|compareTo)',
    r'Ljava/lang/(Boolean|Byte|Character|Short|Integer|Long|Float|Double|Math|StrictMath);->.*',
    r'Ljava/lang/(String|StringBuilder);->(?!format|toLowerCase|toUpperCase|getBytes|intern).*',
    r'Ljava/lang/Class;->(getName|getSimpleName|desiredAssertionStatus|isInstance|getComponentType|hashCode)',
    r'Ljava/lang/System;->arraycopy',
    r'Ljava/lang/(ThreadLocal|ref/WeakReference);-><init>',
    r'Ljava/util/(ArrayList|ArrayDeque|LinkedList|HashMap|LinkedHashMap|TreeMap|HashSet|LinkedHashSet|TreeSet'
    r'|WeakHashMap|IdentityHashMap|EnumMap|BitSet|PriorityQueue|Collections|Arrays|Objects|Optional'
    r'|AbstractList|AbstractCollection|AbstractMap|AbstractSet|List|Map|Set|Collection|Iterator|ListIterator'
    r'|Map\$Entry|AbstractMap\$\w+)'
    r';->(?!shuffle|forEach|stream|parallel\w*|sort|toString).*',
    r'Ljava/util/concurrent/(ConcurrentHashMap|ConcurrentLinkedQueue|ConcurrentLinkedDeque|CopyOnWriteArrayList'
    r'|CopyOnWriteArraySet);->(<init>|put|putIfAbsent|get|add|size|isEmpty)',
    r'Ljava/util/concurrent/atomic/Atomic\w+;->(<init>|get|set|lazySet|newUpdater|incrementAndGet'
    r'|getAndIncrement|addAndGet|getAndAdd|compareAndSet|decrementAndGet)',
    r'Ljava/util/concurrent/locks/Reentrant(ReadWrite)?Lock;-><init>',
    r'Ljava/util/concurrent/TimeUnit;->(to\w+|convert|ordinal|values)',
    r'Ljava/util/(regex/Pattern;->(compile|quote)|UUID;->fromString|Comparator;->.*)',
    r'Ljava/nio/(charset/Charset;->forName|ByteBuffer;->wrap)',
    r'Ljava/math/(BigInteger|BigDecimal);->(<init>|valueOf|pow|shiftLeft|subtract|add|multiply)',
    r'Landroid/graphics/(Rect|RectF|Point|PointF);-><init>',
    r'Landroid/graphics/Color;->(rgb|argb|parseColor|red|green|blue|alpha)',
    r'Landroid/util/(SparseArray|SparseIntArray|SparseBooleanArray|LongSparseArray|ArrayMap|ArraySet|Property'
    r'|Pair|Size|SizeF|FloatProperty|IntProperty);->(<init>|put|append|add|create|get|size)',
    r'Landroid/view/animation/(Linear|Accelerate|Decelerate|AccelerateDecelerate|Overshoot|Anticipate|Base)'
    r'Interpolator;-><init>',
)))
# Static fields of Java and Android which are the same in the Zygote and in every app
ALLOWED_FIELDS = re.compile('|'.join((
    r'Landroid/os/Build(\$VERSION)?;->.*',
    r'Ljava/lang/(Boolean|Byte|Character|Short|Integer|Long|Float|Double|Void);->.*',
    r'Ljava/util/Collections;->EMPTY_.*',
    r'Ljava/util/Locale;->(ROOT|US|ENGLISH)',
    r'Ljava/util/concurrent/TimeUnit;->.*',
    r'Ljava/nio/charset/StandardCharsets;->.*',
    r'Ljava/nio/ByteOrder;->.*',
    r'Ljava/math/(BigInteger|BigDecimal|RoundingMode);->.*',
    r'Landroid/graphics/(PorterDuff\$Mode|Bitmap\$Config|Paint\$\w+|Shader\$TileMode|Path\$\w+|Region\$Op|BlendMode'
    r'|Matrix\$ScaleToFit);->.*',
    r'Landroid/widget/ImageView\$ScaleType;->.*',
)))

# Length of the instructions, in units of 2 bytes
LENGTHS = [1] * 256
for first, last, length in (
        (0x02, 0x02, 2), (0x03, 0x03, 3), (0x05, 0x05, 2), (0x06, 0x06, 3), (0x08, 0x08, 2), (0x09, 0x09, 3),
        (0x13, 0x13, 2), (0x14, 0x14, 3), (0x15, 0x16, 2), (0x17, 0x17, 3), (0x18, 0x18, 5), (0x19, 0x1a, 2),
        (0x1b, 0x1b, 3), (0x1c, 0x1c, 2), (0x1f, 0x20, 2), (0x22, 0x23, 2), (0x24, 0x26, 3), (0x29, 0x29, 2),
        (0x2a, 0x2c, 3), (0x2d, 0x3d, 2), (0x44, 0x6d, 2), (0x6e, 0x72, 3), (0x74, 0x78, 3), (0x90, 0xaf, 2),
        (0xd0, 0xe2, 2), (0xfa, 0xfb, 4), (0xfc, 0xfd, 3), (0xfe, 0xff, 2)):
    LENGTHS[first:last + 1] = [length] * (last + 1 - first)


class DexClass:
    def __init__(self, superclass, interfaces, is_interface, methods):
        self.superclass = superclass
        self.interfaces = interfaces
        self.is_interface = is_interface
        # name and signature -> (flags, function which reads the code)
        self.methods = methods
        self.has_clinit = '<clinit>()V' in methods
        self.has_defaults = any(not flags & (ACC_ABSTRACT | ACC_STATIC) for flags, _ in methods.values())


class Dex:
    def __init__(self, data):
        self.data = data

    def u16(self, offset):
        return struct.unpack_from('<H', self.data, offset)[0]

    def u32(self, offset):
        return struct.unpack_from('<I', self.data, offset)[0]

    def uleb(self, offset):
        result = shift = 0
        while True:
            byte = self.data[offset]
            offset += 1
            result |= (byte & 0x7f) << shift
            if byte < 0x80:
                return result, offset
            shift += 7

    def classes(self):
        """Yields (descriptor, DexClass). A dex file of version 41 can have several headers."""
        header = 0
        while header < len(self.data):
            if self.data[header:header + 4] != b'dex\n':
                raise ValueError('not a dex file')
            yield from DexHeader(self.data, header).read()
            header += self.u32(header + 0x20)


class DexHeader(Dex):
    def __init__(self, data, header):
        super().__init__(data)
        self.header = header
        self.strings, self.types, self.protos, self.fields, self.methods = (
            self.u32(header + x) for x in (0x3c, 0x44, 0x4c, 0x54, 0x5c))

    def string(self, index):
        _, offset = self.uleb(self.u32(self.strings + 4 * index))
        return self.data[offset:self.data.index(0, offset)].decode('utf-8', 'surrogateescape')

    def type_name(self, index):
        return self.string(self.u32(self.types + 4 * index))

    def type_list(self, offset):
        if not offset:
            return []
        return [self.type_name(self.u16(offset + 4 + 2 * i)) for i in range(self.u32(offset))]

    def method(self, index):
        """Returns (class, name and signature)."""
        owner, proto, name = struct.unpack_from('<HHI', self.data, self.methods + 8 * index)
        _, result, parameters = struct.unpack_from('<3I', self.data, self.protos + 12 * proto)
        return self.type_name(owner), '%s(%s)%s' % (
            self.string(name), ''.join(self.type_list(parameters)), self.type_name(result))

    def field(self, index):
        """Returns (class, name)."""
        owner, _, name = struct.unpack_from('<HHI', self.data, self.fields + 8 * index)
        return self.type_name(owner), self.string(name)

    def read(self):
        for i in range(self.u32(self.header + 0x60)):
            index, access, superclass, interfaces, _, _, class_data, _ = struct.unpack_from(
                '<8I', self.data, self.u32(self.header + 0x64) + 32 * i)
            methods = {}
            if class_data:
                counts = []
                offset = class_data
                for _ in range(4):
                    count, offset = self.uleb(offset)
                    counts.append(count)
                for _ in range(2 * (counts[0] + counts[1])):
                    _, offset = self.uleb(offset)
                for count in counts[2:]:
                    method = 0
                    for _ in range(count):
                        diff, offset = self.uleb(offset)
                        method += diff
                        flags, offset = self.uleb(offset)
                        code, offset = self.uleb(offset)
                        methods[self.method(method)[1]] = flags, lambda code=code: self.code(code)
            yield self.type_name(index), DexClass(
                None if superclass == NO_INDEX else self.type_name(superclass), self.type_list(interfaces),
                bool(access & ACC_INTERFACE), methods)

    def code(self, offset):
        """Yields (kind, class, name) of everything in the code which matters here."""
        if not offset:
            return
        start = offset + 16
        end = start + 2 * self.u32(offset + 12)
        while start < end:
            unit = self.u16(start)
            opcode = unit & 0xff
            if opcode == 0 and unit:
                # Tables of switch and arrays
                size = self.u16(start + 2)
                if unit == 0x100:
                    start += 2 * (size * 2 + 4)
                elif unit == 0x200:
                    start += 2 * (size * 4 + 2)
                else:
                    start += 2 * ((size * self.u32(start + 4) + 1) // 2 + 4)
                continue
            if 0x60 <= opcode <= 0x66:
                yield ('sget', *self.field(self.u16(start + 2)))
            elif 0x67 <= opcode <= 0x6d:
                yield ('sput', *self.field(self.u16(start + 2)))
            elif opcode == 0x22:
                yield 'new', self.type_name(self.u16(start + 2)), ''
            elif 0x6e <= opcode <= 0x72 or 0x74 <= opcode <= 0x78:
                kind = ('virtual', 'super', 'direct', 'static', 'interface')[(opcode - 0x6e) % 6]
                yield (kind, *self.method(self.u16(start + 2)))
            elif opcode in (0x1d, 0x1e) or opcode >= 0xfa:
                yield 'other', '', 'synchronized' if opcode < 0xfa else 'method handle'
            start += 2 * LENGTHS[opcode]


def descriptor(name):
    return 'L' + name.replace('.', '/') + ';'


class Checker:
    """Everything which can run is a node: (class, None) is the initialization of a class, (class, method)
    a method. A node is fine if its own code is, and all nodes which it needs are."""

    def __init__(self, classes, initialized):
        self.classes = classes
        self.initialized = initialized
        self.subclasses = collections.defaultdict(list)
        for name, cls in classes.items():
            for parent in [cls.superclass, *cls.interfaces]:
                self.subclasses[parent].append(name)
        self.needs = {}
        # node -> why it isn't fine
        self.reasons = {}

    def check(self, names):
        """Returns {class: pass} for the ones which can be initialized."""
        todo = [(x, None) for x in names]
        while todo:
            node = todo.pop()
            if node not in self.needs:
                self.needs[node] = set()
                reason = self.read(node, self.needs[node])
                if reason:
                    self.reasons[node] = reason
                todo.extend(self.needs[node])

        for group in self.groups():
            if sum(method is None for _, method in group) > 1:
                for node in group:
                    self.reasons.setdefault(node, 'they need each other')

        used_by = collections.defaultdict(list)
        for node, needs in self.needs.items():
            for other in needs:
                used_by[other].append(node)
        todo = list(self.reasons)
        while todo:
            node = todo.pop()
            for user in used_by[node]:
                if user not in self.reasons:
                    self.reasons[user] = node
                    todo.append(user)

        return {x: self.pass_of(x) for x in names if (x, None) not in self.reasons}

    def pass_of(self, name):
        """Only for the statistics, see the start of this file."""
        steps = [x for x in self.chain(name) if x in self.classes and self.classes[x].has_clinit]
        if not steps:
            return 1
        return 3 if any(self.needs[x, None] - {(y, None) for y in self.chain(x)} for x in steps) else 2

    def chain(self, name):
        cls = self.classes.get(name)
        if cls is None:
            return [name]
        return [name, *(y for x in self.parents(cls) for y in self.chain(x))]

    def why(self, name):
        """The path from a class to the code which can't run in the Zygote."""
        node = name, None
        path = []
        while isinstance(node, tuple):
            path.append(node[0][1:-1] + ('.' + node[1] if node[1] else ''))
            node = self.reasons.get(node)
        return path, node

    def parents(self, cls):
        """What ART initializes before a class, see ClassLinker::InitializeClass()."""
        if cls.is_interface:
            return []
        return [cls.superclass, *self.default_interfaces(cls.interfaces)]

    def default_interfaces(self, names):
        for name in names:
            cls = self.classes.get(name)
            if cls is None:
                # From Android or another library, it's not known here if it has default methods
                yield name
            else:
                if cls.has_defaults:
                    yield name
                yield from self.default_interfaces(cls.interfaces)

    def read(self, node, needs):
        """Adds what the node needs. Returns a reason if it has code which can't run in the Zygote."""
        owner, method = node
        cls = self.classes.get(owner)
        if cls is None:
            return None if owner in self.initialized else 'not in the APK: ' + owner
        if method is None:
            needs.update((x, None) for x in self.parents(cls))
            if not cls.has_clinit:
                return None
            method = '<clinit>()V'
        flags, code = cls.methods[method]
        if flags & ACC_NATIVE:
            return 'native code'
        for kind, target, name in code():
            if kind == 'other':
                return name
            inside = target in self.classes
            if kind == 'sget':
                if inside:
                    needs.add((target, None))
                elif not ALLOWED_FIELDS.fullmatch(target + '->' + name):
                    return 'reads %s.%s' % (target, name)
            elif kind == 'sput':
                if target != owner or method != '<clinit>()V':
                    return 'changes %s.%s' % (target, name)
            elif kind == 'new':
                if inside:
                    needs.add((target, None))
            elif target.startswith('['):
                if not name.startswith('clone('):
                    return 'calls %s.%s' % (target, name)
            else:
                reason = self.read_call(kind, target, name, needs)
                if reason:
                    return reason
        needs.discard((owner, None))
        return None

    def read_call(self, kind, target, name, needs):
        found = self.find(target, name)
        if found is None or found not in self.classes:
            # Defined by Java or Android
            for x in (found, target):
                if x and ALLOWED.fullmatch('%s->%s' % (x, name.split('(')[0])):
                    break
            else:
                return 'calls %s.%s' % (found or target, name)
            if target not in self.classes:
                return None
        else:
            needs.add((found, name))
            if kind == 'static':
                needs.add((found, None))
        if kind in ('virtual', 'interface'):
            # It isn't known here which class it is
            todo = list(self.subclasses[target])
            seen = set()
            while todo:
                x = todo.pop()
                if x not in seen:
                    seen.add(x)
                    todo.extend(self.subclasses[x])
                    if name in self.classes[x].methods:
                        needs.add((x, name))
                    if len(seen) > 200:
                        return 'calls %s.%s, which has too many versions' % (target, name)
        return None

    def find(self, name, method):
        """Returns the class which has the method. That can be the first one which isn't in the APK."""
        todo = [name]
        outside = None
        while todo:
            x = todo.pop(0)
            cls = self.classes.get(x)
            if cls is None:
                outside = outside or x
                continue
            if method in cls.methods:
                return x
            todo.append(cls.superclass)
            todo.extend(cls.interfaces)
        return outside

    def groups(self):
        """Nodes which need each other (Tarjan's algorithm, without recursion)."""
        index, low, stack, on_stack = {}, {}, [], set()
        for root in self.needs:
            if root in index:
                continue
            work = [(root, iter(self.needs[root]))]
            index[root] = low[root] = len(index)
            stack.append(root)
            on_stack.add(root)
            while work:
                node, others = work[-1]
                for other in others:
                    if other not in index:
                        index[other] = low[other] = len(index)
                        stack.append(other)
                        on_stack.add(other)
                        work.append((other, iter(self.needs[other])))
                        break
                    if other in on_stack:
                        low[node] = min(low[node], index[other])
                else:
                    work.pop()
                    if work:
                        low[work[-1][0]] = min(low[work[-1][0]], low[node])
                    if low[node] == index[node]:
                        group = []
                        while not group or group[-1] != node:
                            group.append(stack.pop())
                            on_stack.discard(group[-1])
                        yield group


def read_list(path):
    with open(path, encoding='utf-8') as f:
        return [x for x in (line.strip() for line in f) if x and not x.startswith('#')]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--apk', required=True, help='APK with the common libraries')
    parser.add_argument('--classes', required=True, help='classes to preload')
    parser.add_argument('--android', required=True, help="preloaded-classes of Android's framework")
    parser.add_argument('--initialize', required=True, help='classes whose static initializer is worth running')
    parser.add_argument('--out', required=True)
    parser.add_argument('--why', action='store_true', help="print why the other classes can't be initialized")
    args = parser.parse_args()

    classes = {}
    with zipfile.ZipFile(args.apk) as apk:
        for name in apk.namelist():
            if re.fullmatch(r'classes\d*\.dex', name):
                classes.update(Dex(apk.read(name)).classes())
    if not classes:
        sys.exit('no classes in ' + args.apk)

    initialized = {descriptor(x) for x in read_list(args.android)}
    initialized.add('Ljava/lang/Object;')
    found = [x for x in read_list(args.classes) if descriptor(x) in classes]
    checker = Checker(classes, initialized)
    ready = checker.check([descriptor(x) for x in found])
    wanted = {descriptor(x) for x in read_list(args.initialize)}
    unused = [x for x, step in ready.items() if step > 1 and x not in wanted]
    for x in unused:
        del ready[x]
        checker.reasons[x, None] = "SystemUI doesn't initialize it"
    with open(args.out, 'w', encoding='utf-8') as out:
        for name in found:
            if descriptor(name) in ready:
                out.write('+' + name + '\n')
        for name in found:
            if descriptor(name) not in ready:
                out.write(name + '\n')
    passes = collections.Counter(ready.values())
    print('%d classes, %d of them can be initialized: %d without a static initializer, %d only use constants, '
          '%d use other classes. %d more could be, but SystemUI doesn\'t need them' % (
              len(found), len(ready), passes[1], passes[2], passes[3], len(unused)))
    if args.why:
        for name in found:
            if descriptor(name) not in ready:
                path, reason = checker.why(descriptor(name))
                print('%s: %s' % (' > '.join(path), reason))


if __name__ == '__main__':
    main()
