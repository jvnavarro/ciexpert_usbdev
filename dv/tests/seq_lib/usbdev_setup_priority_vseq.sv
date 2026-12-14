/*Verify that the final slot of the Rx FIFO is reserved for use by SETUP packets only. The final slot of the Rx FIFO buffer shall never be assigned to an OUT DATA packet because it could force the USB device to be unresponsive to a SETUP DATA packet.

- Configure the USB device to receive SETUP packets on Endpoint Zero.

- Configure endpoint 1 to receive OUT DATA packets.

- Place 1 buffer in the Available SETUP Buffer FIFO.

- Place 8 buffers in the Available OUT Buffer FIFO.

- Transmit 7 OUT DATA packets to endpoint 1, checking that each packet is ACKed, but do not read from Rx FIFO.

- Check that the Rx FIFO contains 7 buffers.

- Transmit 1 OUT DATA packet to endpoint 1.

- Verify that the OUT DATA packet is NAKed as expected.

- Check that the Rx FIFO depth is still 7.

- Transmit a SETUP DATA packet to Endpoint Zero, checking that the packet is ACKed.

- Check that the Rx FIFO depth is now 8.

- Read the packets from the Rx FIFO, checking the properties of each of the 7 OUT DATA packets and the final 1 SETUP DATA packet in turn.
*/

class usbdev_setup_priority_vseq extends  usbdev_rx_full_vseq;
    `uvm_object_utils(usbdev_setup_priority_vseq)

    function new(string name= "usbdev_setup_priority_vseq");
        super.new(name);
    endfunction

    virtual task body();

    endtask
endclass