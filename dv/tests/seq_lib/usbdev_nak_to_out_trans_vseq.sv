/*Verify that the device sends out NAK responses to OUT transactions when available buffer is empty and RX FIFO is full.

- Send out packets to the device at such a rate that avbuffer gets empty and RX FIFO becomes full.

- Verify that the device unable to consume packets at such a rate will set NAK responses even though endpoint is enabled.
*/

class usbdev_nak_to_out_trans_vseq extends usbdev_smoke_vseq;
  `uvm_object_utils(usbdev_nak_to_out_trans_vseq)

  function new(string name = "usbdev_nak_to_out_trans_vseq");
    super.new(name);
  endfunction

  virtual task body();
    configure_and_connect();  // already provides 1 buffer to the AV OUT FIFO

    // 1. Provide 7 OUT buffers in total (one per packet that the RX FIFO accepts)

    // 2. Send 7 OUT packets and check the ACK of each one, without reading the rxfifo.
    //    The AV OUT FIFO is now empty and the RX FIFO is full for OUT packets

    // 3. Send one more OUT packet (endpoint still enabled) and check the DUT answers NAK
  endtask

endclass
