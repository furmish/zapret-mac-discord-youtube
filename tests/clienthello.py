import struct

# Build a TLS 1.2 ClientHello by hand instead of asking the host TLS stack
# for one. ssl.MemoryBIO produces whatever the linked library offers: macOS
# ships LibreSSL 2.8.3, which emits about 200 bytes, while the CI runner has
# OpenSSL 4, whose post-quantum key shares push the record past 1500 bytes
# and change how the engine segments it. The engine only needs a record it
# can parse and find the SNI in, so pin the bytes here and keep the tests
# measuring the engine rather than the local TLS version.


def client_hello(host):
    name = host.encode()
    sni = struct.pack('!HHHBH', 0, len(name) + 5, len(name) + 3, 0, len(name)) + name
    # One cipher suite, null compression, SNI only.
    body = (
        b'\x03\x03'
        + bytes(32)
        + b'\x00'
        + struct.pack('!H', 2) + b'\x00\x2f'
        + b'\x01\x00'
        + struct.pack('!H', len(sni)) + sni
    )
    handshake = b'\x01' + struct.pack('!I', len(body))[1:] + body
    return b'\x16\x03\x01' + struct.pack('!H', len(handshake)) + handshake
