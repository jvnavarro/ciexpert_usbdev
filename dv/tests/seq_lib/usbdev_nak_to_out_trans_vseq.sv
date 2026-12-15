/*Verify that the device sends out NAK responses to OUT transactions when available buffer is empty and RX FIFO is full.

- Send out packets to the device at such a rate that avbuffer gets empty and RX FIFO becomes full.

- Verify that the device unable to consume packets at such a rate will set NAK responses even though endpoint is enabled.
*/

class usbdev_nak_to_out_trans_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_nak_to_out_trans_vseq)

  function new(string name = "usbdev_nak_to_out_trans_vseq");
    super.new(name);
  endfunction

  virtual task body();
    // 1. rx_full body: the AV OUT FIFO is empty and the RX FIFO is full
    super.body();

    // 2. One more OUT packet (endpoint still enabled): the DUT cannot take it, expect NAK.
    // After the SETUP the endpoint expects DATA1 (odd index); a wrong toggle would get an ACK instead
    send_no_pop(1'b0, RX_FIFO_DEPTH + 1, usb_transaction::PID_NAK);
  endtask

endclass
