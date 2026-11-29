"""Host-visible DMA ring ABI and independent byte-lane utilities."""

from dataclasses import dataclass
from enum import IntEnum
import struct
import zlib


COUNTER_BITS = 32
U32_MASK = (1 << COUNTER_BITS)-1
U64_MASK = (1 << 64)-1
RECORD_BYTES = 32
MAX_PAYLOAD = 512
LANES = 8
MAX_AXI_BEATS = 16
MAX_SEGMENTS = 8
AXI_PAGE = 4096
RING_RECORD = struct.Struct("<QQQQ")
SEGMENT_RECORD = struct.Struct("<QII")
FLAG_IRQ = 1
FLAG_CRC = 2
FLAG_VERIFY = 4
VALID_FLAGS = FLAG_IRQ|FLAG_CRC|FLAG_VERIFY


class Opcode(IntEnum):
    PULL = 1
    PUSH = 2
    FENCE = 3
    READBACK = 4
    GATHER = 5
    SCATTER = 6
    SEGMENT_DIGEST = 7


class Status(IntEnum):
    OK = 0
    BAD_OP = 1
    BAD_DESC = 2
    ADDRESS = 3
    READ_ERROR = 4
    WRITE_ERROR = 5
    CRC_ERROR = 6
    STREAM_FORMAT = 7
    CAPTURE_TIMEOUT = 8
    VERIFY_ERROR = 9
    SEGMENT_ERROR = 10
    CHAIN_ERROR = 11
    CHAIN_STALE = 12


class AxiResponse(IntEnum):
    OKAY = 0
    EXOKAY = 1
    SLVERR = 2
    DECERR = 3


def bounded(value, bits, label):
    """Check integer field width before packing the descriptor or command."""
    if not isinstance(value, int) or not 0 <= value < 1<<bits:
        raise ValueError(f"{label} must fit in unsigned {bits} bits")
    return value


def packed_fields(*fields):
    """Combine unsigned fields from most to least significant position."""
    image = 0
    for field,width in fields:
        image = (image << width) | bounded(field,width,"packed field")
    return image


def round_beats(byte_count):
    """Calculate the number of aligned bus beats required for this byte count."""
    if byte_count < 0:
        raise ValueError("negative byte count")
    return (byte_count+LANES-1)//LANES


def rounded(byte_count):
    """Return the transfer footprint rounded up to a whole beat."""
    return round_beats(byte_count)*LANES


def crc32(data):
    """Calculate the Ethernet-style IEEE CRC over the active payload bytes."""
    return zlib.crc32(data)&U32_MASK


def add_pointer(counter, increment=1):
    """Advance an absolute ring cursor modulo 2^32."""
    bounded(counter,32,"ring pointer")
    if increment < 0:
        raise ValueError("ring pointer cannot move backwards")
    return (counter+increment)&U32_MASK


def distance(newer, older):
    """Return the modulo-2^32 distance between two absolute ring cursors."""
    bounded(newer,32,"newer ring pointer")
    bounded(older,32,"older ring pointer")
    return (newer-older)&U32_MASK


@dataclass(frozen=True)
class Region:
    start: int
    stop: int

    def __post_init__(self):
        """Require a positive, nonwrapping half-open address interval."""
        bounded(self.start,64,"region start")
        if not self.start < self.stop <= 1<<64:
            raise ValueError("invalid half-open address bounds")

    def contains(self, address, size):
        """Check whether the entire byte span fits inside this half-open region."""
        return size >= 0 and self.start <= address <= self.stop and address+size <= self.stop

    def overlaps(self, other):
        """Check whether the two half-open address intervals share any byte."""
        return self.start < other.stop and other.start < self.stop

    @property
    def size(self):
        """Return the number of bytes in this configured memory range."""
        return self.stop-self.start


@dataclass(frozen=True)
class Ring:
    base: int
    entries: int

    def __post_init__(self):
        """Check the ring's power-of-two depth, alignment and address bounds."""
        if self.entries < 2 or self.entries >= 1<<31 or self.entries & (self.entries-1):
            raise ValueError("ring depth must be a power of two in the monotonic counter half range")
        bounded(self.base,64,"ring base")
        if self.base%RECORD_BYTES:
            raise ValueError("ring base must be record aligned")
        if self.base+self.entries*RECORD_BYTES >= 1<<64:
            raise ValueError("ring footprint wraps the physical address space")

    def address(self, index):
        """Translate an absolute ring position into the corresponding byte address."""
        bounded(index,32,"ring index")
        return self.base+(index & (self.entries-1))*RECORD_BYTES

    def live(self, producer, consumer):
        """Check and return occupied entries between the two wrapped cursors."""
        occupancy = distance(producer,consumer)
        if occupancy > self.entries:
            raise ValueError(f"pointer distance {occupancy} exceeds ring depth {self.entries}")
        return occupancy

    @property
    def region(self):
        """Return the full half-open memory region occupied by the ring."""
        return Region(self.base,self.base+self.entries*RECORD_BYTES)

    def spans(self, begin, count):
        """Enumerate slot addresses for consecutive absolute positions, including wrap."""
        bounded(begin,32,"first counter")
        if not 0 <= count <= self.entries:
            raise ValueError("ring span count exceeds depth")
        return tuple(self.address(add_pointer(begin,index)) for index in range(count))


@dataclass(frozen=True)
class QueueConfig:
    sq: Ring
    cq: Ring
    aperture: Region

    def __post_init__(self):
        """Check queue ID, ring geometry and nonoverlapping address regions."""
        if self.aperture.stop > U64_MASK:
            raise ValueError("exclusive DMA aperture bound must fit in 64 bits")
        if self.aperture.start%LANES or self.aperture.stop%LANES:
            raise ValueError("aperture endpoints must be bus-beat aligned")
        regions = self.regions
        for i, a in enumerate(regions):
            if any(a.overlaps(b) for b in regions[i+1:]):
                raise ValueError("SQ, CQ and data aperture must not overlap within a queue")

    @property
    def regions(self):
        """Return the queue-owned half-open regions in ABI order."""
        return self.sq.region, self.cq.region, self.aperture

    def overlaps(self, other):
        """Check whether any byte is claimed by both queues."""
        return any(first.overlaps(second) for first in self.regions for second in other.regions)


@dataclass(frozen=True)
class Descriptor:
    op: int
    length: int = 0
    address: int = 0
    cookie: int = 0
    flags: int = 0
    tag: int = 0
    expected_crc: int = 0
    reserved: int = 0

    def __post_init__(self):
        """Check descriptor fields fit their on-wire widths."""
        for value, width, name in (
            (self.op,8,"opcode"),(self.length,32,"payload length"),(self.address,64,"DMA address"),
            (self.cookie,64,"cookie"),(self.flags,8,"flags"),(self.tag,16,"tag"),
            (self.expected_crc,32,"expected CRC"),(self.reserved,32,"reserved data"),
        ):
            bounded(value,width,name)

    @property
    def check_crc(self):
        """Return the descriptor flag that enables a payload CRC check."""
        return bool(self.flags & FLAG_CRC)

    @property
    def immediate_irq(self):
        """Return the descriptor flag that bypasses IRQ moderation."""
        return bool(self.flags & FLAG_IRQ)

    @property
    def verify_write(self):
        """Return the PUSH flag that compares AXI readback to the captured bytes."""
        return bool(self.flags & FLAG_VERIFY)

    @property
    def segmented(self):
        """Return whether address and reserved fields name a segment table."""
        return self.op in (Opcode.GATHER, Opcode.SCATTER, Opcode.SEGMENT_DIGEST)

    @property
    def pull(self):
        """Return whether to send the assembled bytes to the device stream."""
        return self.op in (Opcode.PULL, Opcode.GATHER)

    @property
    def push(self):
        """Return whether to receive a frame into the DMA worker."""
        return self.op in (Opcode.PUSH, Opcode.SCATTER)

    def words(self):
        """Return the protocol record as fixed-width little-endian bus words."""
        first = packed_fields((self.op,8),(self.flags,8),(self.tag,16),(self.length,32))
        fourth = packed_fields((self.reserved,32),(self.expected_crc,32))
        return (first,self.address,self.cookie,fourth)

    def encode(self):
        """Serialize the validated protocol record into its exact wire layout."""
        return RING_RECORD.pack(*self.words())

    @classmethod
    def from_words(cls, words):
        """Decode a descriptor from the expected fixed-width word sequence."""
        first, address, cookie, fourth = words
        return cls(first>>56,length=first&U32_MASK,address=address,cookie=cookie,
                   flags=(first>>48)&255,tag=(first>>32)&65535,
                   expected_crc=fourth&U32_MASK,reserved=fourth>>32)

    @classmethod
    def decode(cls, data):
        """Validate the byte size and unpack the protocol record by field."""
        if len(data) != RECORD_BYTES:
            raise ValueError("descriptor must contain exactly 32 bytes")
        return cls.from_words(RING_RECORD.unpack(data))

    def validate(self, aperture, max_segments=MAX_SEGMENTS):
        """Check the record for inconsistent fields before it can be encoded or consumed."""
        if self.flags & ~VALID_FLAGS or (self.expected_crc and not self.check_crc):
            return Status.BAD_DESC
        if self.verify_write and not self.push:
            return Status.BAD_DESC
        if self.segmented:
            if not 1 <= self.reserved <= max_segments:
                return Status.BAD_DESC
        elif self.reserved:
            return Status.BAD_DESC
        if self.op == Opcode.FENCE:
            if self.length or self.address or self.check_crc:
                return Status.BAD_DESC
        elif not (self.segmented or self.pull or self.push or self.op == Opcode.READBACK):
            return Status.BAD_OP
        elif not 1 <= self.length <= MAX_PAYLOAD or self.address%LANES:
            return Status.ADDRESS
        elif not aperture.contains(
            self.address, self.reserved*SEGMENT_RECORD.size if self.segmented else rounded(self.length),
        ):
            return Status.ADDRESS
        return Status.OK


@dataclass(frozen=True)
class Segment:
    """One little-endian 16-byte gather/scatter table entry."""

    address: int
    length: int
    reserved: int = 0

    def __post_init__(self):
        bounded(self.address,64,"segment address")
        bounded(self.length,32,"segment byte count")
        bounded(self.reserved,32,"segment reserved word")

    def encode(self):
        return SEGMENT_RECORD.pack(self.address,self.length,self.reserved)


def segment_plan(descriptor, aperture, table, max_segments=MAX_SEGMENTS):
    """Decode ordered segments and reject a plan before any payload effects."""
    if not descriptor.segmented or descriptor.validate(aperture,max_segments) != Status.OK:
        raise ValueError("invalid segmented descriptor")
    if len(table) != descriptor.reserved*SEGMENT_RECORD.size:
        raise ValueError("segment table length differs from descriptor count")
    protected = [Region(descriptor.address, descriptor.address+len(table))]
    regions = []
    total = 0
    for index, fields in enumerate(SEGMENT_RECORD.iter_unpack(table)):
        item = Segment(*fields)
        footprint = rounded(item.length)
        if item.reserved or not item.length or item.address%LANES or (
            index+1 != descriptor.reserved and item.length%LANES
        ):
            raise ValueError(f"segment {index} has invalid fields or nonfinal alignment")
        if not aperture.contains(item.address,footprint):
            raise ValueError(f"segment {index} lies outside the payload aperture")
        region = Region(item.address,item.address+footprint)
        if any(region.overlaps(prior) for prior in protected):
            raise ValueError(f"segment {index} overlaps a prior segment or its table")
        protected.append(region)
        regions.append(item)
        total += item.length
    if total != descriptor.length:
        raise ValueError("segment lengths do not sum to packet size")
    return tuple(regions)


@dataclass(frozen=True)
class Completion:
    status: Status
    op: int
    tag: int
    length: int
    cookie: int
    crc: int
    queue: int
    timestamp: int

    def __post_init__(self):
        """Check response fields and lengths fit the completion record geometry."""
        Status(self.status)
        for value,width,label in (
            (self.op,8,"opcode"),(self.tag,16,"tag"),(self.length,32,"byte count"),
            (self.cookie,64,"cookie"),(self.crc,32,"computed CRC"),(self.queue,8,"queue"),
            (self.timestamp,64,"completion timestamp"),
        ):
            bounded(value,width,label)
        if self.status != Status.OK and self.length:
            raise ValueError("error completion reports a nonzero byte count")

    @classmethod
    def of_descriptor(cls, descriptor, queue, status, timestamp, computed_crc=0):
        """Construct a completion while preserving the descriptor identity and status."""
        byte_count = descriptor.length if status == Status.OK else 0
        digest_status = (Status.OK,Status.CRC_ERROR,Status.WRITE_ERROR,Status.VERIFY_ERROR)
        reported_crc = computed_crc if status in digest_status else 0
        return cls(status,descriptor.op,descriptor.tag,byte_count,descriptor.cookie,reported_crc,
                   queue,timestamp)

    def words(self):
        """Return the protocol record as fixed-width little-endian bus words."""
        first = packed_fields((self.status,8),(self.op,8),(self.tag,16),(self.length,32))
        third = packed_fields((self.crc,32),(self.queue,8),(0,24))
        return first,self.cookie,third,self.timestamp

    def encode(self):
        """Serialize the validated protocol record into its exact wire layout."""
        return RING_RECORD.pack(*self.words())

    @classmethod
    def decode(cls, data):
        """Validate the byte size and unpack the protocol record by field."""
        if len(data) != RECORD_BYTES:
            raise ValueError("completion must contain exactly 32 bytes")
        first, cookie, third, timestamp = RING_RECORD.unpack(data)
        if third & 0xffffff:
            raise ValueError("reserved completion bits must be zero")
        return cls(Status(first>>56),(first>>48)&255,(first>>32)&65535,first&U32_MASK,
                   cookie,third>>32,(third>>24)&255,timestamp)

    def matches(self, other, *, compare_time=True):
        """Compare captured completion fields, optionally masking volatile information."""
        if compare_time:
            return self == other
        return self.words()[:3] == other.words()[:3]


@dataclass(frozen=True)
class Burst:
    address: int
    beats: int

    def __post_init__(self):
        """Require an aligned nonempty AXI burst inside a single 4 KiB page."""
        bounded(self.address,64,"AXI burst address")
        if self.address%LANES or not 1 <= self.beats <= MAX_AXI_BEATS:
            raise ValueError("unaligned or oversize burst")
        if self.address%AXI_PAGE+self.beats*LANES > AXI_PAGE:
            raise ValueError("AXI burst cannot cross 4 KiB")
        if self.address+self.beats*LANES > 1<<64:
            raise ValueError("AXI burst address wraps")

    @property
    def axlen(self):
        """Encode beat count as the AXI burst length field."""
        return self.beats-1

    @property
    def byte_count(self):
        """Return the complete bus footprint represented by this burst."""
        return self.beats*LANES

    def addresses(self):
        """Enumerate beat addresses in their required increasing bus order."""
        for index in range(self.beats):
            yield self.address+index*LANES


def burst_plan(address, length):
    """Partition a rounded AXI transfer at the burst size and page boundaries."""
    bounded(address,64,"transfer address")
    if address%LANES or length < 0:
        raise ValueError("DMA needs a beat-aligned start and nonnegative length")
    if address+rounded(length) > 1<<64:
        raise ValueError("rounded transfer wraps the address space")
    remain = round_beats(length)
    position = address
    while remain:
        page_capacity = (AXI_PAGE-position%AXI_PAGE)//LANES
        count = min(page_capacity,remain,MAX_AXI_BEATS)
        yield Burst(position,count)
        remain -= count
        position += count*LANES


@dataclass(frozen=True)
class Beat:
    data: int
    keep: int
    first: bool
    last: bool

    def __post_init__(self):
        """Check the AXI payload width, mask and packet marker types."""
        bounded(self.data,64,"stream data")
        bounded(self.keep,8,"stream keep")

    @property
    def payload(self):
        """Return the payload bytes selected by the validated keep mask."""
        if self.keep == 0 or self.keep & (self.keep+1):
            raise ValueError(f"bad contiguous keep 0x{self.keep:02x}")
        return self.data.to_bytes(LANES,"little")[:len(bin(self.keep))-2]

    def as_tuple(self):
        """Return a stable tuple of stream beat fields for fixture comparison."""
        return self.data,self.keep,int(self.first),int(self.last)


def packet_beats(data):
    """Split bytes into stream beats and set the markers for a complete packet."""
    if not data:
        raise ValueError("empty body has no stream representation")
    for offset in range(0,len(data),LANES):
        chunk = data[offset:offset+LANES]
        yield Beat(int.from_bytes(chunk,"little"),(1<<len(chunk))-1,
                   offset == 0,offset+len(chunk) == len(data))


def collect_packet(beats, length, timed_out=False):
    """Validate a sequence of captured beats and reconstruct the complete packet."""
    received = bytearray()
    for i, beat in enumerate(beats):
        if beat.first != (i == 0):
            return Status.STREAM_FORMAT,b""
        try:
            data = beat.payload
        except ValueError:
            return Status.STREAM_FORMAT,b""
        received.extend(data)
        if len(received) > length:
            return Status.STREAM_FORMAT,b""
        if beat.last:
            if i+1 != len(beats) or len(received) != length:
                return Status.STREAM_FORMAT,b""
            return Status.OK,bytes(received)
        if beat.keep != 255 or len(received) >= length:
            return Status.STREAM_FORMAT,b""
    return (Status.CAPTURE_TIMEOUT if timed_out else Status.STREAM_FORMAT),b""


def write_beat_payload(data, burst, data_offset):
    """Build AXI write data and strobe masks for one planned burst."""
    for index,address in enumerate(burst.addresses()):
        start = data_offset+index*LANES
        chunk = data[start:start+LANES]
        if not chunk:
            raise ValueError("burst contains bytes outside transfer")
        yield address, int.from_bytes(chunk,"little"), (1<<len(chunk))-1, index+1==burst.beats
